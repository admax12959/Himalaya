import Darwin
import Foundation
import Testing
import HimalayaCore
import HimalayaInfra

@Suite("Compute Infra Foundation Tests (Phase 2A)", .serialized)
struct ComputeInfraFoundationTests {

    private func makeTempDir(_ label: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("himalaya-compute-infra-\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func writeExecutableScript(_ content: String, at url: URL) throws {
        try AtomicFileStore.writeAtomically(Data(content.utf8), to: url, permissions: 0o700)
    }

    private func python3URL() throws -> URL {
        let candidates = [
            "/usr/bin/python3",
            "/opt/homebrew/bin/python3",
            "/usr/local/bin/python3",
            "/Library/Frameworks/Python.framework/Versions/Current/bin/python3"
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
        throw NSError(domain: "ComputeInfraFoundationTests", code: 1, userInfo: [NSLocalizedDescriptionKey: "python3 not found"])
    }

    private func waitForFile(_ url: URL, timeoutSeconds: Double = 10.0) async throws -> String {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if FileManager.default.fileExists(atPath: url.path),
               let data = try? Data(contentsOf: url),
               let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !text.isEmpty
            {
                return text
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        throw NSError(domain: "ComputeInfraFoundationTests", code: 2, userInfo: [NSLocalizedDescriptionKey: "Timed out waiting for \(url.lastPathComponent)"])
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

    // MARK: - 1. FD-3 Parent-Death Guard & StreamingProcessSession

    @Test("01. FD-3 parent-death guard terminates child via SIGTERM when parent stdin pipe closes")
    func fd3ParentDeathGuardTerminatesOnStdinClose() async throws {
        let dir = try makeTempDir("fd3-term")
        defer { try? FileManager.default.removeItem(at: dir) }

        let pidFile = dir.appendingPathComponent("target.pid")
        let targetScript = dir.appendingPathComponent("target.sh")
        try writeExecutableScript(
            """
            #!/bin/sh
            echo "$$" > "\(pidFile.path)"
            echo "READY"
            sleep 30
            """,
            at: targetScript
        )

        let config = ParentDeathGuardBuilder.makeConfiguration(
            targetExecutable: targetScript,
            targetArguments: [],
            gracePeriodMs: 300
        )
        #expect(config.enableStdin == true)
        let shellScript = config.arguments[1]
        #expect(shellScript.contains("exec 3<&0 </dev/null"))

        let session = try StreamingProcessSession.launch(configuration: config)
        let targetPIDText = try await waitForFile(pidFile)
        let targetPID = try #require(pid_t(targetPIDText))
        #expect(kill(targetPID, 0) == 0)

        let t0 = ContinuousClock.now
        session.closeStdin()
        let result = await session.waitUntilExited()
        let elapsed = ContinuousClock.now - t0

        #expect(elapsed < .seconds(5))
        #expect(result.exitCode != 0)
        #expect(await waitUntilPIDDead(targetPID))
    }

    @Test("02. FD-3 parent-death guard escalates to SIGKILL when target ignores SIGTERM")
    func fd3ParentDeathGuardEscalatesToSigkill() async throws {
        let dir = try makeTempDir("fd3-kill")
        defer { try? FileManager.default.removeItem(at: dir) }

        let pidFile = dir.appendingPathComponent("stubborn.pid")
        let targetScript = dir.appendingPathComponent("stubborn.sh")
        try writeExecutableScript(
            """
            #!/bin/sh
            trap '' TERM
            echo "$$" > "\(pidFile.path)"
            while true; do
              sleep 1
            done
            """,
            at: targetScript
        )

        let config = ParentDeathGuardBuilder.makeConfiguration(
            targetExecutable: targetScript,
            targetArguments: [],
            gracePeriodMs: 200
        )
        let session = try StreamingProcessSession.launch(configuration: config)
        let targetPIDText = try await waitForFile(pidFile)
        let targetPID = try #require(pid_t(targetPIDText))
        #expect(kill(targetPID, 0) == 0)

        let t0 = ContinuousClock.now
        session.closeStdin()
        _ = await session.waitUntilExited()
        let elapsed = ContinuousClock.now - t0

        #expect(elapsed < .seconds(5))
        #expect(await waitUntilPIDDead(targetPID))
    }

    @Test("03. StreamingProcessSession immediately SIGKILLs process group on non-interactive OAuth stderr")
    func nonInteractiveOAuthStderrImmediateProcessGroupKill() async throws {
        let dir = try makeTempDir("oauth-kill")
        defer { try? FileManager.default.removeItem(at: dir) }

        let childPIDFile = dir.appendingPathComponent("grandchild.pid")
        let fakeCLI = dir.appendingPathComponent("fake-colab.sh")
        try writeExecutableScript(
            """
            #!/bin/sh
            sleep 30 &
            echo "$!" > "\(childPIDFile.path)"
            printf "To authorize colab-cli, visit this URL in any browser:" >&2
            sleep 30
            """,
            at: fakeCLI
        )

        let config = StreamingProcessConfiguration(
            executable: fakeCLI,
            arguments: [],
            enableStdin: false,
            timeout: .seconds(10),
            abortOnNonInteractiveOAuthPrompt: true
        )
        let t0 = ContinuousClock.now
        let session = try StreamingProcessSession.launch(configuration: config)

        let grandchildPIDText = try await waitForFile(childPIDFile)
        let grandchildPID = try #require(pid_t(grandchildPIDText))

        var sawStderr = false
        var exitResult: StreamingProcessExitResult?
        for await event in session.events {
            switch event {
            case .stderrLine(let line):
                if line.contains("To authorize colab-cli") {
                    sawStderr = true
                }
            case .exited(let res):
                exitResult = res
            case .stdoutLine:
                break
            }
        }
        let elapsed = ContinuousClock.now - t0

        #expect(sawStderr)
        #expect(exitResult?.oauthPromptDetected == true)
        #expect(exitResult?.timedOut == false)
        #expect(elapsed < .seconds(5))
        #expect(await waitUntilPIDDead(grandchildPID))
    }

    @Test("04. StreamingProcessSession supports interactive stdin streaming and records ManagedProcessInspector identity tuple")
    func interactiveStdinAndIdentitySnapshot() async throws {
        let dir = try makeTempDir("stdin-echo")
        defer { try? FileManager.default.removeItem(at: dir) }

        let echoScript = dir.appendingPathComponent("echo.sh")
        try writeExecutableScript(
            """
            #!/bin/sh
            echo "BOOTED"
            IFS= read -r line
            echo "ECHO:$line"
            """,
            at: echoScript
        )

        let session = try StreamingProcessSession.launch(
            configuration: StreamingProcessConfiguration(
                executable: echoScript,
                enableStdin: true,
                abortOnNonInteractiveOAuthPrompt: false
            )
        )

        let snapshot = try #require(session.identitySnapshot)
        #expect(snapshot.pid == session.pid)
        #expect(snapshot.uid == getuid())
        #expect(snapshot.startTimestamp.tvSec > 0)
        #expect(snapshot.executablePath != nil)

        var lines: [String] = []
        var exitResult: StreamingProcessExitResult?
        for await event in session.events {
            switch event {
            case .stdoutLine(let line):
                lines.append(line)
                if line == "BOOTED" {
                    try session.writeStdinLine("hello-colab")
                    session.closeStdin()
                }
            case .exited(let res):
                exitResult = res
            case .stderrLine:
                break
            }
        }

        #expect(lines == ["BOOTED", "ECHO:hello-colab"])
        #expect(exitResult == StreamingProcessExitResult(exitCode: 0))
    }

    // MARK: - 2. OpenSSH Tunnel Command Builder

    @Test("05. OpenSSHTunnelCommandBuilder enforces hardened flags, escapes % to %%, and forbids remote port 8080")
    func openSSHTunnelBuilderEscapingAndValidation() throws {
        let rawProxy = "/opt/python/bin/python3 -P -c 'guard' -- --config '/tmp/dir%h/state%p.json' -s 'run%r'"
        let escaped = try OpenSSHTunnelCommandBuilder.escapeProxyCommand(rawProxy)
        #expect(escaped == "/opt/python/bin/python3 -P -c 'guard' -- --config '/tmp/dir%%h/state%%p.json' -s 'run%%r'")
        #expect(!escaped.replacingOccurrences(of: "%%", with: "").contains("%"))

        let spec = OpenSSHTunnelSpec(
            localPort: 8000,
            remotePort: 8001,
            proxyCommand: rawProxy,
            identityFilePath: "/tmp/test_id_ed25519"
        )
        let args = try OpenSSHTunnelCommandBuilder.buildArguments(spec: spec)
        #expect(args.contains("-N"))
        #expect(args.contains("-T"))
        #expect(args.contains("-F"))
        #expect(args.contains("/dev/null"))
        #expect(args.contains("ExitOnForwardFailure=yes"))
        #expect(args.contains("BatchMode=yes"))
        #expect(args.contains("127.0.0.1:8000:127.0.0.1:8001"))
        #expect(args.contains("ProxyCommand=\(escaped)"))
        #expect(args.contains("IdentitiesOnly=yes"))

        let forbidden8080 = OpenSSHTunnelSpec(
            localPort: 8080,
            remotePort: 8080,
            proxyCommand: rawProxy
        )
        #expect(throws: StreamingProcessError.forbiddenRemotePort(8080)) {
            _ = try OpenSSHTunnelCommandBuilder.buildArguments(spec: forbidden8080)
        }

        let newlineInjection = OpenSSHTunnelSpec(
            localPort: 8000,
            remotePort: 8001,
            proxyCommand: "echo ok\nPermitLocalCommand yes"
        )
        #expect(throws: StreamingProcessError.self) {
            _ = try OpenSSHTunnelCommandBuilder.buildArguments(spec: newlineInjection)
        }
    }

    // MARK: - 3. AppSupportPaths & ComputeSecretStore Permissions & Symlink Rejection

    @Test("06. AppSupportPaths compute layout enforces 0700 permissions, symlink rejection, and safe account IDs")
    func appSupportPathsComputeLayoutAndSecurity() throws {
        let dir = try makeTempDir("paths-compute")
        defer { try? FileManager.default.removeItem(at: dir) }

        let root = dir.appendingPathComponent("support", isDirectory: true)
        let paths = AppSupportPaths(rootURL: root)
        try paths.ensureBaseDirectories()

        for expectedDir in [paths.computeDirectoryURL, paths.computeAccountsDirectoryURL] {
            var st = stat()
            #expect(lstat(expectedDir.path, &st) == 0)
            #expect((st.st_mode & 0o777) == 0o700)
        }
        #expect(paths.computeSecretsFileURL.path == paths.computeDirectoryURL.appendingPathComponent("secrets.json").path)
        #expect(paths.computeHistoryFileURL.path == paths.computeDirectoryURL.appendingPathComponent("history.json").path)

        let acctDir = try paths.ensureComputeAccountDirectory(accountID: "acct_01-primary")
        var acctStat = stat()
        #expect(lstat(acctDir.path, &acctStat) == 0)
        #expect((acctStat.st_mode & 0o777) == 0o700)
        let stateURL = try paths.computeAccountStateFileURL(accountID: "acct_01-primary")
        #expect(stateURL.lastPathComponent == "colab-state.json")

        #expect(throws: AppSupportPathsError.self) {
            _ = try paths.computeAccountDirectoryURL(accountID: "../escape")
        }
        #expect(throws: AppSupportPathsError.self) {
            _ = try paths.computeAccountDirectoryURL(accountID: "a/b")
        }

        // Symlink at compute directory must fail closed.
        let symlinkRoot = dir.appendingPathComponent("symlink-root", isDirectory: true)
        try FileManager.default.createDirectory(at: symlinkRoot, withIntermediateDirectories: true)
        let decoy = dir.appendingPathComponent("decoy", isDirectory: true)
        try FileManager.default.createDirectory(at: decoy, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: symlinkRoot.appendingPathComponent("compute"),
            withDestinationURL: decoy
        )
        let poisonedPaths = AppSupportPaths(rootURL: symlinkRoot)
        #expect(throws: AtomicFileStoreError.self) {
            try poisonedPaths.ensureBaseDirectories()
        }
    }

    @Test("07. ComputeSecretStore persists 0600 secrets via FIFOPersistenceQueue and rejects symlinks")
    func computeSecretStorePermissionsAndSymlinkRejection() async throws {
        let dir = try makeTempDir("secret-store")
        defer { try? FileManager.default.removeItem(at: dir) }

        let paths = AppSupportPaths(rootURL: dir.appendingPathComponent("support", isDirectory: true))
        let store = ComputeSecretStore(paths: paths)

        #expect(try store.hasToken(for: .huggingFaceToken) == false)
        try await store.setToken("hf_testSecretValue1234", for: .huggingFaceToken)

        var st = stat()
        #expect(lstat(paths.computeSecretsFileURL.path, &st) == 0)
        #expect((st.st_mode & 0o777) == 0o600)

        #expect(try store.token(for: .huggingFaceToken) == "hf_testSecretValue1234")
        let preview = try store.maskedPreview(for: .huggingFaceToken)
        #expect(preview == "hf_****1234")

        await #expect(throws: ComputeSecretStoreError.self) {
            try await store.setToken("bad\nsecret", for: .huggingFaceToken)
        }

        try await store.clearAll()
        #expect(!FileManager.default.fileExists(atPath: paths.computeSecretsFileURL.path))
        #expect(try store.load().isEmpty)

        // Symlink rejection on write and read
        let realFile = dir.appendingPathComponent("real-secrets.json")
        try AtomicFileStore.writeAtomically(Data("keep".utf8), to: realFile, permissions: 0o600)
        let linkFile = dir.appendingPathComponent("link-secrets.json")
        try FileManager.default.createSymbolicLink(at: linkFile, withDestinationURL: realFile)

        let symlinkStore = ComputeSecretStore(fileURL: linkFile)
        await #expect(throws: AtomicFileStoreError.self) {
            try await symlinkStore.setToken("hf_shouldNotWrite", for: .huggingFaceToken)
        }
        #expect(throws: AtomicFileStoreError.self) {
            _ = try symlinkStore.load()
        }
        #expect(try String(data: AtomicFileStore.readData(at: realFile), encoding: .utf8) == "keep")
    }

    // MARK: - 4. ColabHistoryRedactor 4-State Scrubbing

    @Test("08. ColabHistoryRedactor scrubs raw, Python repr, single JSON, and double JSON escaped secrets atomically with 0600")
    func historyRedactorFourStateScrubbing() async throws {
        let dir = try makeTempDir("history-redact")
        defer { try? FileManager.default.removeItem(at: dir) }

        let secret = #"hf_a'b"c\d99"#
        let py = try python3URL()

        // Generate authentic Python repr(), single json.dumps(), and double json.dumps() payloads using real python3.
        let genOut = await AsyncProcessRunner.run(
            executable: py,
            arguments: [
                "-c",
                """
                import json, sys
                s = sys.argv[1]
                r = repr(s)
                line1 = json.dumps({"event_type": "exec", "raw": s})
                line2 = json.dumps({"event_type": "exec", "code": f"os.environ['HF_TOKEN'] = {r}"})
                line3 = json.dumps({"event_type": "nested", "payload": json.dumps({"code": f"os.environ['HF_TOKEN'] = {r}", "raw": s})})
                sys.stdout.write(line1 + "\\n" + line2 + "\\n" + line3 + "\\n")
                """,
                secret
            ],
            timeout: .seconds(15)
        )
        #expect(genOut.exitCode == 0)
        #expect(genOut.stdout.contains("hf_a"))

        let historyURL = try ColabHistoryRedactor.historyFileURL(homeDirectory: dir, sessionName: "gpu-run-1")
        try AtomicFileStore.writeAtomically(Data(genOut.stdout.utf8), to: historyURL, permissions: 0o644)

        // Path traversal and malformed session names must fail closed.
        for badSession in ["../../evil", "../escape", ".hidden", "", "a/b", String(repeating: "a", count: 64), "bad..name"] {
            #expect(throws: ComputeSecretStoreError.self) {
                _ = try ColabHistoryRedactor.historyFileURL(homeDirectory: dir, sessionName: badSession)
            }
        }

        // Secrets shorter than 4 UTF-8 bytes must not corrupt JSONL keys/structure.
        let shortCheck = ColabHistoryRedactor.redactText(
            #"{"event_type":"exec","id":"1","code":"ok"}"#,
            secrets: ["id", "ok", "e", "123"]
        )
        #expect(shortCheck.replacements == 0)
        #expect(shortCheck.text == #"{"event_type":"exec","id":"1","code":"ok"}"#)

        // Guarantee redaction triggers even when wrapped operation throws.
        do {
            let _: Int = try await ColabHistoryRedactor.withGuaranteedRedaction(
                historyFileURL: historyURL,
                secrets: [secret]
            ) {
                throw NSError(domain: "SimulatedFailure", code: 42)
            }
            Issue.record("Expected simulated failure to propagate")
        } catch {
            // Expected error path
        }

        var st = stat()
        #expect(lstat(historyURL.path, &st) == 0)
        #expect((st.st_mode & 0o777) == 0o600)

        let scrubbed = String(decoding: try AtomicFileStore.readData(at: historyURL), as: UTF8.self)
        #expect(scrubbed.contains(ColabHistoryRedactor.defaultPlaceholder))
        for variant in ColabHistoryRedactor.redactionVariants(for: [secret]) {
            #expect(!scrubbed.contains(variant), "Unredacted secret variant remained: \(variant)")
        }
        #expect(!scrubbed.contains("hf_a"))
        #expect(!scrubbed.contains("d99"))

        // Symlinked history file must be rejected fail-closed.
        let realHist = dir.appendingPathComponent("real-hist.jsonl")
        let linkHist = dir.appendingPathComponent("link-hist.jsonl")
        try AtomicFileStore.writeAtomically(Data("orig".utf8), to: realHist, permissions: 0o600)
        try FileManager.default.createSymbolicLink(at: linkHist, withDestinationURL: realHist)
        #expect(throws: AtomicFileStoreError.self) {
            _ = try ColabHistoryRedactor.redact(fileURL: linkHist, secrets: [secret])
        }
    }

    // MARK: - 5. Python Bridge Scripts (Isolated Real python3 + Fake Modules)

    @Test("09. Keyring bridge blocks begin-add when legacy token.json exists, supports atomic rollback, timeout, and zero secret leak")
    func keyringBridgeSecurityAndRollbackContracts() async throws {
        let dir = try makeTempDir("keyring-bridge")
        defer { try? FileManager.default.removeItem(at: dir) }

        let py = try python3URL()
        let fakeHome = dir.appendingPathComponent("home", isDirectory: true)
        let fakeSite = dir.appendingPathComponent("site", isDirectory: true)
        let storeFile = dir.appendingPathComponent("fake-keyring.json")
        try FileManager.default.createDirectory(at: fakeHome, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: fakeSite, withIntermediateDirectories: true)

        let fakeKeyringCode = """
        import json, os, time

        class PasswordDeleteError(Exception):
            pass

        class FakeHTTPResponse:
            def __init__(self, status_code):
                self.status_code = status_code

        class FakeBackendError(RuntimeError):
            def __init__(self, message, status_code=None):
                super().__init__(message)
                self.response = FakeHTTPResponse(status_code) if status_code is not None else None

        def _path():
            return os.environ["FAKE_KEYRING_PATH"]

        def _load():
            p = _path()
            if not os.path.exists(p):
                return {}
            with open(p, "r", encoding="utf-8") as fh:
                return json.load(fh)

        def _save(data):
            with open(_path(), "w", encoding="utf-8") as fh:
                json.dump(data, fh)

        def _maybe_fault():
            mode = os.environ.get("FAKE_KEYRING_MODE", "")
            if mode == "hang":
                time.sleep(5.0)
            elif mode == "leak_exc":
                raise FakeBackendError("SENSITIVE_OAUTH_TOKEN_LEAK_XYZ", status_code=403)

        def get_password(service, username):
            _maybe_fault()
            return _load().get(f"{service}::{username}")

        def set_password(service, username, value):
            _maybe_fault()
            if os.environ.get("FAKE_KEYRING_MODE") == "silent_write_drop":
                return
            data = _load()
            data[f"{service}::{username}"] = value
            _save(data)

        def delete_password(service, username):
            _maybe_fault()
            if os.environ.get("FAKE_KEYRING_MODE") == "silent_delete_drop" and service == "google-colab-cli":
                return
            data = _load()
            key = f"{service}::{username}"
            if key not in data:
                raise PasswordDeleteError("missing")
            del data[key]
            _save(data)
        """
        try AtomicFileStore.writeAtomically(
            Data(fakeKeyringCode.utf8),
            to: fakeSite.appendingPathComponent("keyring.py"),
            permissions: 0o600
        )

        // Seed active keyring slot for Account A
        try AtomicFileStore.writeAtomically(
            Data(#"{"google-colab-cli::oauth_token":"token-account-A"}"#.utf8),
            to: storeFile,
            permissions: 0o600
        )

        func runBridge(_ args: [String], extraEnv: [String: String] = [:]) async -> SubprocessOutput {
            var env: [String: String] = [
                "HOME": fakeHome.path,
                "PYTHONPATH": fakeSite.path,
                "FAKE_KEYRING_PATH": storeFile.path
            ]
            for (k, v) in extraEnv { env[k] = v }
            return await AsyncProcessRunner.run(
                executable: py,
                arguments: ["-c", ColabPythonBridgeScripts.keyringSlotBridge] + args,
                environment: env,
                timeout: .seconds(15)
            )
        }

        // 1. Legacy ~/.config/colab-cli/token.json present -> begin-add MUST fail closed without touching active slot
        let legacyTokenURL = fakeHome
            .appendingPathComponent(".config/colab-cli/token.json", isDirectory: false)
        try AtomicFileStore.writeAtomically(Data("{\"token\":\"old\"}".utf8), to: legacyTokenURL, permissions: 0o600)

        let blocked = await runBridge(["begin-add"])
        #expect(blocked.exitCode == 2)
        #expect(blocked.stdout.contains("legacy_token_file_present"))
        let storeAfterBlock = String(decoding: try AtomicFileStore.readData(at: storeFile), as: UTF8.self)
        #expect(storeAfterBlock.contains("token-account-A"))

        // Remove legacy token.json and test full begin-add -> duplicate begin-add block -> rollback-add
        try FileManager.default.removeItem(at: legacyTokenURL)
        let beginOut = await runBridge(["begin-add"])
        #expect(beginOut.exitCode == 0)
        #expect(beginOut.stdout.contains("\"backed_up_previous\":true"))
        #expect(!beginOut.stdout.contains("token-account-A"))

        // Second begin-add while backup exists must fail closed to protect backup
        let dupBegin = await runBridge(["begin-add"])
        #expect(dupBegin.exitCode == 2)
        #expect(dupBegin.stdout.contains("pending_backup_exists"))

        // Rollback restores Account A verbatim and clears pending backup
        let rollbackOut = await runBridge(["rollback-add"])
        #expect(rollbackOut.exitCode == 0)
        #expect(rollbackOut.stdout.contains("\"restored_previous\":true"))
        let storeAfterRollback = String(decoding: try AtomicFileStore.readData(at: storeFile), as: UTF8.self)
        #expect(storeAfterRollback.contains("token-account-A"))
        #expect(!storeAfterRollback.contains("__himalaya_pending_add_backup__"))

        // 2. Timeout enforcement on hung keyring backend
        let timeoutOut = await runBridge(["--timeout", "0.2", "status"], extraEnv: ["FAKE_KEYRING_MODE": "hang"])
        #expect(timeoutOut.exitCode == 1)
        #expect(timeoutOut.stdout.contains("keyring_timeout"))
        #expect(timeoutOut.stdout.contains("TimeoutError"))

        // 3. Exception redaction: class name + HTTP status only, NEVER str(exc)
        let leakOut = await runBridge(["status"], extraEnv: ["FAKE_KEYRING_MODE": "leak_exc"])
        #expect(leakOut.exitCode == 1)
        #expect(leakOut.stdout.contains("FakeBackendError"))
        #expect(leakOut.stdout.contains("\"http_status\":403"))
        #expect(!leakOut.stdout.contains("SENSITIVE_OAUTH_TOKEN_LEAK_XYZ"))
        #expect(!leakOut.stderr.contains("SENSITIVE_OAUTH_TOKEN_LEAK_XYZ"))

        // 4. begin-add read-back delete verification: silent delete failure rolls back pending backup and fails closed
        let silentDelOut = await runBridge(["begin-add"], extraEnv: ["FAKE_KEYRING_MODE": "silent_delete_drop"])
        #expect(silentDelOut.exitCode == 1)
        #expect(silentDelOut.stdout.contains("active_slot_delete_failed"))
        let storeAfterSilentDel = String(decoding: try AtomicFileStore.readData(at: storeFile), as: UTF8.self)
        #expect(!storeAfterSilentDel.contains("__himalaya_pending_add_backup__"))
        #expect(storeAfterSilentDel.contains("token-account-A"))

        // 5. switch-slot protections: pending_backup_exists, active_account_not_adopted, refreshed token sync, and delete-slot active protection
        let acctAOld = #"{"token":"access-A-v1","refresh_token":"rt-A","client_id":"cid-1"}"#
        let acctARefreshed = #"{"token":"access-A-v2","refresh_token":"rt-A","client_id":"cid-1"}"#
        let acctBToken = #"{"token":"access-B-v1","refresh_token":"rt-B","client_id":"cid-1"}"#
        let unadoptedToken = #"{"token":"access-native","refresh_token":"rt-native","client_id":"cid-1"}"#

        let seededUnadopted: [String: String] = [
            "google-colab-cli::oauth_token": unadoptedToken,
            "dev.himalaya.colab.slot::acct-A": acctAOld,
            "dev.himalaya.colab.slot::acct-B": acctBToken
        ]
        try AtomicFileStore.writeAtomically(try JSONEncoder().encode(seededUnadopted), to: storeFile, permissions: 0o600)

        let unadoptedSwitch = await runBridge(["--known", "acct-A", "--known", "acct-B", "switch-slot", "acct-B"])
        #expect(unadoptedSwitch.exitCode == 2)
        #expect(unadoptedSwitch.stdout.contains("active_account_not_adopted"))
        let afterUnadopted = try JSONDecoder().decode([String: String].self, from: AtomicFileStore.readData(at: storeFile))
        #expect(afterUnadopted["google-colab-cli::oauth_token"] == unadoptedToken)

        // Seed refreshed acct-A as active + verify switch-slot syncs access-A-v2 back into acct-A before activating acct-B
        let seededRefreshed: [String: String] = [
            "google-colab-cli::oauth_token": acctARefreshed,
            "dev.himalaya.colab.slot::acct-A": acctAOld,
            "dev.himalaya.colab.slot::acct-B": acctBToken
        ]
        try AtomicFileStore.writeAtomically(try JSONEncoder().encode(seededRefreshed), to: storeFile, permissions: 0o600)

        let switchOK = await runBridge(["--known", "acct-A", "--known", "acct-B", "switch-slot", "acct-B"])
        #expect(switchOK.exitCode == 0)
        #expect(switchOK.stdout.contains("\"synced_outgoing\":\"acct-A\""))
        let afterSwitch = try JSONDecoder().decode([String: String].self, from: AtomicFileStore.readData(at: storeFile))
        #expect(afterSwitch["dev.himalaya.colab.slot::acct-A"] == acctARefreshed)
        #expect(afterSwitch["google-colab-cli::oauth_token"] == acctBToken)

        // delete-slot must refuse deleting currently active slot acct-B
        let delActive = await runBridge(["--known", "acct-A", "--known", "acct-B", "delete-slot", "acct-B"])
        #expect(delActive.exitCode == 2)
        #expect(delActive.stdout.contains("cannot_delete_active_slot"))

        // delete-slot succeeds for inactive slot acct-A
        let delInactive = await runBridge(["--known", "acct-A", "--known", "acct-B", "delete-slot", "acct-A"])
        #expect(delInactive.exitCode == 0)
        let afterDel = try JSONDecoder().decode([String: String].self, from: AtomicFileStore.readData(at: storeFile))
        #expect(afterDel["dev.himalaya.colab.slot::acct-A"] == nil)

        // switch-slot must reject when pending-add backup exists
        let seededPending: [String: String] = [
            "dev.himalaya.colab.slot::__himalaya_pending_add_backup__": #"{"present":true,"value":"x"}"#,
            "dev.himalaya.colab.slot::acct-B": acctBToken
        ]
        try AtomicFileStore.writeAtomically(try JSONEncoder().encode(seededPending), to: storeFile, permissions: 0o600)
        let pendingSwitch = await runBridge(["--known", "acct-B", "switch-slot", "acct-B"])
        #expect(pendingSwitch.exitCode == 2)
        #expect(pendingSwitch.stdout.contains("pending_backup_exists"))
    }

    @Test("10. proxy_guard.py forces os._exit(3) on Client.assign even inside try/except and exits 3 when symbol missing")
    func proxyGuardForcesOsExit3() async throws {
        let dir = try makeTempDir("proxy-guard")
        defer { try? FileManager.default.removeItem(at: dir) }

        let py = try python3URL()

        // Case A: CLI tries to call Client().assign() inside `except Exception:` (must STILL die with exit 3 via os._exit)
        let siteWithAssign = dir.appendingPathComponent("site-assign/colab_cli", isDirectory: true)
        try FileManager.default.createDirectory(at: siteWithAssign, withIntermediateDirectories: true)
        try AtomicFileStore.writeAtomically(Data("".utf8), to: siteWithAssign.appendingPathComponent("__init__.py"), permissions: 0o600)
        try AtomicFileStore.writeAtomically(
            Data("""
            class Client:
                def assign(self, *args, **kwargs):
                    return "SHOULD_NEVER_RUN"
            """.utf8),
            to: siteWithAssign.appendingPathComponent("client.py"),
            permissions: 0o600
        )
        try AtomicFileStore.writeAtomically(
            Data("""
            from colab_cli.client import Client
            def main():
                try:
                    Client().assign("fake-notebook")
                except Exception:
                    pass
                print("SWALLOWED_EXCEPTION")
            """.utf8),
            to: siteWithAssign.appendingPathComponent("cli.py"),
            permissions: 0o600
        )

        let blockedOut = await AsyncProcessRunner.run(
            executable: py,
            arguments: ["-c", ColabPythonBridgeScripts.proxyGuard, "ssh", "--proxy-mode", "-s", "demo"],
            environment: ["PYTHONPATH": dir.appendingPathComponent("site-assign").path],
            timeout: .seconds(15)
        )
        #expect(blockedOut.exitCode == 3)
        #expect(!blockedOut.stdout.contains("SWALLOWED_EXCEPTION"))
        #expect(blockedOut.stderr.contains("Blocked forbidden Client.assign"))

        // Case B: Client.assign symbol missing -> fail-closed exit 3
        let siteMissing = dir.appendingPathComponent("site-missing/colab_cli", isDirectory: true)
        try FileManager.default.createDirectory(at: siteMissing, withIntermediateDirectories: true)
        try AtomicFileStore.writeAtomically(Data("".utf8), to: siteMissing.appendingPathComponent("__init__.py"), permissions: 0o600)
        try AtomicFileStore.writeAtomically(
            Data("class Client:\n    pass\n".utf8),
            to: siteMissing.appendingPathComponent("client.py"),
            permissions: 0o600
        )
        try AtomicFileStore.writeAtomically(
            Data("def main():\n    print('RAN_UNPROTECTED')\n".utf8),
            to: siteMissing.appendingPathComponent("cli.py"),
            permissions: 0o600
        )

        let missingOut = await AsyncProcessRunner.run(
            executable: py,
            arguments: ["-c", ColabPythonBridgeScripts.proxyGuard],
            environment: ["PYTHONPATH": dir.appendingPathComponent("site-missing").path],
            timeout: .seconds(15)
        )
        #expect(missingOut.exitCode == 3)
        #expect(!missingOut.stdout.contains("RAN_UNPROTECTED"))
        #expect(missingOut.stderr.contains("Missing Client.assign symbol"))

        // Case C: --himalaya-account-id remaps keyring to SLOT_SERVICE without falling back to ACTIVE_SERVICE
        let siteIsolated = dir.appendingPathComponent("site-isolated", isDirectory: true)
        let siteIsolatedColab = siteIsolated.appendingPathComponent("colab_cli", isDirectory: true)
        try FileManager.default.createDirectory(at: siteIsolatedColab, withIntermediateDirectories: true)
        try AtomicFileStore.writeAtomically(Data("".utf8), to: siteIsolatedColab.appendingPathComponent("__init__.py"), permissions: 0o600)
        try AtomicFileStore.writeAtomically(Data("class Client:\n    def assign(self, *a, **kw):\n        return None\n".utf8), to: siteIsolatedColab.appendingPathComponent("client.py"), permissions: 0o600)
        try AtomicFileStore.writeAtomically(
            Data("""
            import json, sys, keyring
            def main():
                tok = keyring.get_password("google-colab-cli", "oauth_token")
                print(json.dumps({"argv": sys.argv[1:], "tok": tok}))
            """.utf8),
            to: siteIsolatedColab.appendingPathComponent("cli.py"),
            permissions: 0o600
        )
        try AtomicFileStore.writeAtomically(
            Data("""
            STORE = {
                ("google-colab-cli", "oauth_token"): "ACTIVE_A_SECRET",
                ("dev.himalaya.colab.slot", "acct-B"): "SLOT_B_SECRET",
            }
            def get_password(svc, user):
                return STORE.get((svc, user))
            def set_password(svc, user, val):
                STORE[(svc, user)] = val
            def delete_password(svc, user):
                STORE.pop((svc, user), None)
            """.utf8),
            to: siteIsolated.appendingPathComponent("keyring.py"),
            permissions: 0o600
        )
        let slotOK = await AsyncProcessRunner.run(
            executable: py,
            arguments: [
                "-c", ColabPythonBridgeScripts.proxyGuard,
                "--himalaya-account-id", "acct-B",
                "ssh", "--proxy-mode", "-s", "demo"
            ],
            environment: ["PYTHONPATH": siteIsolated.path],
            timeout: .seconds(15)
        )
        #expect(slotOK.exitCode == 0)
        #expect(slotOK.stdout.contains("SLOT_B_SECRET"))
        #expect(!slotOK.stdout.contains("ACTIVE_A_SECRET"))
        #expect(!slotOK.stdout.contains("--himalaya-account-id"))

        let slotMissing = await AsyncProcessRunner.run(
            executable: py,
            arguments: [
                "-c", ColabPythonBridgeScripts.proxyGuard,
                "--himalaya-account-id", "acct-MISSING",
                "ssh", "--proxy-mode", "-s", "demo"
            ],
            environment: ["PYTHONPATH": siteIsolated.path],
            timeout: .seconds(15)
        )
        // Phase 1: slot keyring failure exits 4 with `[himalaya-keyring-error]`, strictly separated from Client.assign exit 3.
        #expect(slotMissing.exitCode == 4)
        #expect(slotMissing.stderr.contains("[himalaya-keyring-error]"))
        #expect(!slotMissing.stderr.contains("[himalaya-proxy-guard]"))
        #expect(!slotMissing.stdout.contains("ACTIVE_A_SECRET"))
    }

    @Test("11. drive_mount keeps WS thread alive on EOF/cancel/failure, persists new kernel_id, catches remote cell error, and verifyFuseDriveMount rejects empty fuse.drive")
    func driveMountFaithfulAutomationAndFuseDriveVerification() async throws {
        let dir = try makeTempDir("drive-faithful")
        defer { try? FileManager.default.removeItem(at: dir) }

        let py = try python3URL()
        let fakeSite = dir.appendingPathComponent("site", isDirectory: true)
        let pkgDir = fakeSite.appendingPathComponent("colab_cli/commands", isDirectory: true)
        try FileManager.default.createDirectory(at: pkgDir, withIntermediateDirectories: true)

        let traceFile = dir.appendingPathComponent("drive-trace.json")
        let persistedSessionFile = dir.appendingPathComponent("persisted-session.json")

        try AtomicFileStore.writeAtomically(Data("".utf8), to: fakeSite.appendingPathComponent("colab_cli/__init__.py"), permissions: 0o600)
        try AtomicFileStore.writeAtomically(Data("".utf8), to: pkgDir.appendingPathComponent("__init__.py"), permissions: 0o600)
        try AtomicFileStore.writeAtomically(
            Data("""
            import json, os

            class _FakeSession:
                def __init__(self, name, kernel_id=None, session_id=None):
                    self.name = name
                    self.url = "https://runtime.example"
                    self.token = "rt-tok"
                    self.endpoint = "ep-drive-1"
                    self.kernel_id = kernel_id
                    self.session_id = session_id

            class _FakeStore:
                def _path(self):
                    return os.environ["DRIVE_PERSISTED_SESSION_PATH"]
                def get(self, name):
                    if name != "demo":
                        return None
                    with open(self._path(), "r", encoding="utf-8") as fh:
                        data = json.load(fh)
                    return _FakeSession(name, kernel_id=data.get("kernel_id"), session_id=data.get("session_id"))
                def add(self, s):
                    with open(self._path(), "w", encoding="utf-8") as fh:
                        json.dump({"kernel_id": s.kernel_id, "session_id": s.session_id}, fh)

            class _State:
                def __init__(self):
                    self.config_path = None
                    self.store = _FakeStore()
                def get_session(self, name):
                    return self.store.get(name)

            state = _State()
            """.utf8),
            to: fakeSite.appendingPathComponent("colab_cli/common.py"),
            permissions: 0o600
        )

        // Multi-threaded faithful replica of google-colab-cli automation.py + jupyter_kernel_client wsclient:
        // - colab_request_hook runs on a background WebSocket thread (catching only Exception, NOT BaseException!)
        // - Main thread blocks on shell_queue.get(timeout=2.0) waiting for execute_reply delivered ONLY if
        //   the WS thread survives colab_request_hook AND stdin_channel.send was called.
        // - run_automation finally calls state.store.add(s) with the stale pre-mount SessionState (kernel_id=None).
        try AtomicFileStore.writeAtomically(
            Data("""
            import json, os, queue, sys, threading

            INTERACTIVE_AUTOMATION_TIMEOUT_SEC = 120.0

            def _record(key, value):
                path = os.environ["DRIVE_TRACE_PATH"]
                data = {}
                if os.path.exists(path):
                    with open(path, "r", encoding="utf-8") as fh:
                        data = json.load(fh)
                data[key] = value
                with open(path, "w", encoding="utf-8") as fh:
                    json.dump(data, fh)

            def open_url_in_browser(uri):
                raise AssertionError("browser should not auto-open")

            def show_drive_auth_url(uri):
                raise AssertionError("original show_drive_auth_url should be patched")

            class _FakeSessionProtocol:
                def msg(self, msg_type, content):
                    return {"msg_type": msg_type, "content": content}

            class _FakeStdinChannel:
                def __init__(self, reply_event):
                    self._reply_event = reply_event
                def send(self, reply):
                    _record("last_reply", reply)
                    self._reply_event.set()

            class _FakeWSClient:
                def __init__(self, reply_event):
                    self.session = _FakeSessionProtocol()
                    self.stdin_channel = _FakeStdinChannel(reply_event)

            class ColabRuntime:
                def __init__(
                    self,
                    url,
                    token,
                    session_name=None,
                    history=None,
                    kernel_id=None,
                    session_id=None,
                    on_kernel_started=None,
                    on_session_started=None,
                ):
                    self.kernel_id = kernel_id
                    self.session_id = session_id
                    self.on_kernel_started = on_kernel_started
                    self.on_session_started = on_session_started
                    _record("runtime_kernel_id", kernel_id)
                    self.colab_request_hook = None

                def execute_code(self, code, allow_stdin=False, timeout=None):
                    # Anti-false-green: compile remote Python cell source just like IPython does so string-escaping bugs fail immediately.
                    compile(code, "<remote-drive-cell>", "exec")
                    if self.kernel_id is None:
                        self.kernel_id = "newly-created-kernel-88"
                        if callable(self.on_kernel_started):
                            self.on_kernel_started(self.kernel_id)
                    if self.session_id is None:
                        self.session_id = "newly-created-sess-99"
                        if callable(self.on_session_started):
                            self.on_session_started(self.session_id)

                    shell_queue = queue.Queue()
                    reply_event = threading.Event()
                    wsclient = _FakeWSClient(reply_event)

                    def _ws_connection_thread():
                        msg = {
                            "header": {"msg_id": "hdr-1"},
                            "metadata": {"colab_msg_id": 77},
                            "content": {"request": {"authType": "dfs_ephemeral"}},
                        }
                        # Mirror WebSocketApp._callback + runtime._apply_ws_hook: ONLY catches Exception.
                        # If BaseException escapes, this thread dies and NEVER posts execute_reply -> main thread deadlocks!
                        try:
                            self.colab_request_hook(msg, wsclient)
                        except Exception:
                            pass
                        if reply_event.is_set():
                            shell_queue.put({"msg_type": "execute_reply"})

                    t = threading.Thread(target=_ws_connection_thread, daemon=True)
                    t.start()
                    # Block main thread like wsclient.py:1353 shell_channel.get_msg(timeout=120)
                    shell_queue.get(timeout=2.0)
                    t.join(timeout=1.0)

                    if os.environ.get("DRIVE_REMOTE_CELL_ERROR") == "1":
                        return [{
                            "output_type": "error",
                            "ename": "DriveMountError",
                            "evalue": "SENSITIVE_REMOTE_EVALUE_999",
                            "traceback": ["SENSITIVE_REMOTE_TRACEBACK_999"],
                        }]
                    return []

                def stop(self):
                    pass

            def run_automation(name, op, code, allow_stdin=False, path=None, timeout=None):
                from colab_cli.common import state
                s = state.get_session(name)
                runtime = ColabRuntime(s.url, s.token, session_name=s.name)

                def drivefs_hook(deserialize_msg, wsclient):
                    msg_id = deserialize_msg["metadata"]["colab_msg_id"]
                    show_drive_auth_url("https://accounts.google.example/drive-consent")
                    try:
                        with open("/dev/tty") as tty:
                            tty.readline()
                        raise AssertionError("/dev/tty must be disabled")
                    except (FileNotFoundError, OSError, IOError):
                        try:
                            sys.stdin.readline()
                        except Exception:
                            try:
                                input()
                            except Exception:
                                pass

                    _record("propagated_dryrun_false", True)
                    if os.environ.get("DRIVE_PROPAGATE_STATUS", "200") == "200":
                        reply = wsclient.session.msg(
                            "input_reply",
                            {"value": {"type": "colab_reply", "colab_msg_id": msg_id}},
                        )
                        wsclient.stdin_channel.send(reply)
                    return True

                runtime.colab_request_hook = drivefs_hook
                try:
                    runtime.execute_code(code, allow_stdin=allow_stdin, timeout=timeout)
                finally:
                    # Faithfully mirrors real automation.py:195 writing back stale `s` (kernel_id=None on first mount)
                    state.store.add(s)
                    runtime.stop()
            """.utf8),
            to: pkgDir.appendingPathComponent("automation.py"),
            permissions: 0o600
        )

        let stateConfigPath = dir.appendingPathComponent("acct-state.json").path

        func runDriveScenario(
            initialKernelID: String? = "existing-kernel-42",
            sendCommand: String?,
            propagateStatus: String = "200",
            remoteCellError: Bool = false
        ) async throws -> (exitCode: Int32, events: [String], stderrLines: [String], trace: [String: Any], persisted: [String: Any]) {
            try? FileManager.default.removeItem(at: traceFile)
            let seedObj: [String: Any] = [
                "kernel_id": initialKernelID as Any,
                "session_id": NSNull()
            ]
            let seedData = try JSONSerialization.data(withJSONObject: seedObj)
            try AtomicFileStore.writeAtomically(seedData, to: persistedSessionFile, permissions: 0o600)

            let session = try StreamingProcessSession.launch(
                configuration: StreamingProcessConfiguration(
                    executable: py,
                    arguments: [
                        "-c", ColabPythonBridgeScripts.driveMountBridge,
                        "--config", stateConfigPath,
                        "-s", "demo",
                        "--timeout", "30"
                    ],
                    environment: [
                        "PYTHONPATH": fakeSite.path,
                        "DRIVE_TRACE_PATH": traceFile.path,
                        "DRIVE_PERSISTED_SESSION_PATH": persistedSessionFile.path,
                        "DRIVE_PROPAGATE_STATUS": propagateStatus,
                        "DRIVE_REMOTE_CELL_ERROR": remoteCellError ? "1" : "0"
                    ],
                    enableStdin: true,
                    timeout: .seconds(15),
                    abortOnNonInteractiveOAuthPrompt: false
                )
            )
            var outEvents: [String] = []
            var errLines: [String] = []
            var exitResult: StreamingProcessExitResult?
            for await ev in session.events {
                switch ev {
                case .stdoutLine(let line):
                    outEvents.append(line)
                    if line.contains("\"event\":\"auth_url\"") {
                        if let cmd = sendCommand {
                            try session.writeStdinLine(cmd)
                        }
                        session.closeStdin()
                    }
                case .stderrLine(let line):
                    errLines.append(line)
                case .exited(let res):
                    exitResult = res
                }
            }
            let traceData = try AtomicFileStore.readData(at: traceFile)
            let traceObj = (try JSONSerialization.jsonObject(with: traceData) as? [String: Any]) ?? [:]
            let persistedData = try AtomicFileStore.readData(at: persistedSessionFile)
            let persistedObj = (try JSONSerialization.jsonObject(with: persistedData) as? [String: Any]) ?? [:]
            return (exitResult?.exitCode ?? -1, outEvents, errLines, traceObj, persistedObj)
        }

        // Case 1: EOF on stdinPipe MUST keep WS thread alive so shell_queue receives execute_reply in ms (no 2s/120s deadlock!),
        // MUST NOT penetrate to dryrun=false, MUST inject existing kernel_id, and MUST send error colab_reply
        let eofRes = try await runDriveScenario(sendCommand: nil)
        #expect(eofRes.exitCode == 4)
        #expect(eofRes.events.contains { $0.contains("\"event\":\"cancelled\"") })
        #expect(eofRes.trace["runtime_kernel_id"] as? String == "existing-kernel-42")
        #expect(eofRes.trace["propagated_dryrun_false"] == nil)
        let eofReplyContent = (eofRes.trace["last_reply"] as? [String: Any])?["content"] as? [String: Any]
        let eofReplyValue = eofReplyContent?["value"] as? [String: Any]
        #expect(eofReplyValue?["error"] as? String == "Google Drive access was not given")
        #expect(eofReplyValue?["colab_msg_id"] as? Int == 77)

        // Case 2: explicit "cancel" command behaves identically fail-closed without killing WS thread
        let cancelRes = try await runDriveScenario(sendCommand: "cancel")
        #expect(cancelRes.exitCode == 4)
        #expect(cancelRes.trace["propagated_dryrun_false"] == nil)
        let cancelReplyVal = ((cancelRes.trace["last_reply"] as? [String: Any])?["content"] as? [String: Any])?["value"] as? [String: Any]
        #expect(cancelReplyVal?["error"] as? String == "Google Drive access was not given")

        // Case 3: "continue" + propagation HTTP 500 -> wrapper still sends error colab_reply to unblock VM kernel & exits non-zero
        let failPropRes = try await runDriveScenario(sendCommand: "continue", propagateStatus: "500")
        #expect(failPropRes.exitCode == 1)
        #expect(failPropRes.trace["propagated_dryrun_false"] as? Bool == true)
        #expect(failPropRes.events.contains { $0.contains("drive_propagation_failed") })
        let failReplyVal = ((failPropRes.trace["last_reply"] as? [String: Any])?["content"] as? [String: Any])?["value"] as? [String: Any]
        #expect(failReplyVal?["error"] as? String == "Google Drive access was not given")

        // Case 4: first mount (initial kernel_id == nil) persists newly-created kernel_id & session_id back to store
        let firstMountRes = try await runDriveScenario(initialKernelID: nil, sendCommand: "continue", propagateStatus: "200")
        #expect(firstMountRes.exitCode == 0)
        #expect(firstMountRes.events.contains { $0.contains("\"event\":\"completed\"") })
        #expect(firstMountRes.persisted["kernel_id"] as? String == "newly-created-kernel-88")
        #expect(firstMountRes.persisted["session_id"] as? String == "newly-created-sess-99")

        // Case 5: remote drive.mount cell output_type == "error" fails closed with ename only (never leaks evalue/traceback)
        let remoteErrRes = try await runDriveScenario(sendCommand: "continue", propagateStatus: "200", remoteCellError: true)
        #expect(remoteErrRes.exitCode == 1)
        let allOut = remoteErrRes.events.joined(separator: "\n")
        #expect(allOut.contains("\"error_code\":\"remote_mount_error\""))
        #expect(allOut.contains("\"error_type\":\"DriveMountError\""))
        #expect(!allOut.contains("SENSITIVE_REMOTE_EVALUE_999"))
        #expect(!allOut.contains("SENSITIVE_REMOTE_TRACEBACK_999"))

        // Case 6: verifyFuseDriveMountScript rejects empty fuse.drive (no MyDrive) and accepts real MyDrive
        let mockMountRoot = dir.appendingPathComponent("mock-drive", isDirectory: true)
        try FileManager.default.createDirectory(at: mockMountRoot, withIntermediateDirectories: true)
        let fakeMountsFile = dir.appendingPathComponent("proc-mounts")
        try AtomicFileStore.writeAtomically(
            Data("drive \(mockMountRoot.path) fuse.drive rw,nosuid,nodev 0 0\n".utf8),
            to: fakeMountsFile,
            permissions: 0o600
        )
        let verifyScript = ColabPythonBridgeScripts.verifyFuseDriveMountScript(mountPoint: mockMountRoot.path)
        let emptyFuseOut = await AsyncProcessRunner.run(
            executable: py,
            arguments: ["-c", verifyScript],
            environment: ["HIMALAYA_PROC_MOUNTS_PATH": fakeMountsFile.path],
            timeout: .seconds(15)
        )
        #expect(emptyFuseOut.exitCode == 1)
        #expect(emptyFuseOut.stdout.contains("\"mounted\":false"))
        #expect(emptyFuseOut.stdout.contains("\"fuse_present\":true"))
        #expect(emptyFuseOut.stdout.contains("\"my_drive_present\":false"))

        try FileManager.default.createDirectory(
            at: mockMountRoot.appendingPathComponent("MyDrive", isDirectory: true),
            withIntermediateDirectories: true
        )
        let realFuseOut = await AsyncProcessRunner.run(
            executable: py,
            arguments: ["-c", verifyScript],
            environment: ["HIMALAYA_PROC_MOUNTS_PATH": fakeMountsFile.path],
            timeout: .seconds(15)
        )
        #expect(realFuseOut.exitCode == 0)
        #expect(realFuseOut.stdout.contains("\"mounted\":true"))
        #expect(realFuseOut.stdout.contains("\"my_drive_present\":true"))
    }

    @Test("12. unassignEndpointBridge blocks endpoint traversal, supports cross-account --account-id without slot switch, prunes on 404, and PID stop works")
    func unassignBridgeCrossAccount404AndPidFileStop() async throws {
        let dir = try makeTempDir("unassign-cross")
        defer { try? FileManager.default.removeItem(at: dir) }

        let py = try python3URL()
        let fakeSite = dir.appendingPathComponent("site", isDirectory: true)
        let colabPkg = fakeSite.appendingPathComponent("colab_cli", isDirectory: true)
        let googleOAuthPkg = fakeSite.appendingPathComponent("google/oauth2", isDirectory: true)
        let googleAuthPkg = fakeSite.appendingPathComponent("google/auth/transport", isDirectory: true)
        try FileManager.default.createDirectory(at: colabPkg, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: googleOAuthPkg, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: googleAuthPkg, withIntermediateDirectories: true)

        let keyringFile = dir.appendingPathComponent("keyring.json")
        let localStateFile = dir.appendingPathComponent("local-state.json")

        try AtomicFileStore.writeAtomically(Data("".utf8), to: colabPkg.appendingPathComponent("__init__.py"), permissions: 0o600)
        try AtomicFileStore.writeAtomically(Data("".utf8), to: fakeSite.appendingPathComponent("google/__init__.py"), permissions: 0o600)
        try AtomicFileStore.writeAtomically(Data("".utf8), to: googleOAuthPkg.appendingPathComponent("__init__.py"), permissions: 0o600)
        try AtomicFileStore.writeAtomically(Data("".utf8), to: fakeSite.appendingPathComponent("google/auth/__init__.py"), permissions: 0o600)
        try AtomicFileStore.writeAtomically(Data("".utf8), to: googleAuthPkg.appendingPathComponent("__init__.py"), permissions: 0o600)

        try AtomicFileStore.writeAtomically(
            Data("""
            import json, os
            def get_password(service, username):
                with open(os.environ["FAKE_KEYRING_PATH"], "r", encoding="utf-8") as fh:
                    return json.load(fh).get(f"{service}::{username}")
            def set_password(service, username, value):
                with open(os.environ["FAKE_KEYRING_PATH"], "r", encoding="utf-8") as fh:
                    data = json.load(fh)
                data[f"{service}::{username}"] = value
                with open(os.environ["FAKE_KEYRING_PATH"], "w", encoding="utf-8") as fh:
                    json.dump(data, fh)
            """.utf8),
            to: fakeSite.appendingPathComponent("keyring.py"),
            permissions: 0o600
        )

        try AtomicFileStore.writeAtomically(
            Data("""
            import json
            class Credentials:
                def __init__(self, info):
                    self.info = dict(info)
                    self.expired = bool(info.get("expired", False))
                    self.refresh_token = info.get("refresh_token")
                @classmethod
                def from_authorized_user_info(cls, info):
                    return cls(info)
                def refresh(self, request):
                    self.info["token"] = "refreshed-access-B"
                    self.expired = False
                def to_json(self):
                    return json.dumps(self.info)
            """.utf8),
            to: googleOAuthPkg.appendingPathComponent("credentials.py"),
            permissions: 0o600
        )

        try AtomicFileStore.writeAtomically(
            Data("""
            class Request:
                pass
            class AuthorizedSession:
                def __init__(self, creds):
                    self.creds = creds
            """.utf8),
            to: googleAuthPkg.appendingPathComponent("requests.py"),
            permissions: 0o600
        )

        try AtomicFileStore.writeAtomically(
            Data("""
            import os
            class _Resp:
                def __init__(self, status_code):
                    self.status_code = status_code
            class _HTTPError(RuntimeError):
                def __init__(self, status_code):
                    super().__init__("http_error")
                    self.response = _Resp(status_code)
            class Prod:
                pass
            class Client:
                def __init__(self, env, session):
                    self.session = session
                    self.active = {"ep-cross-1"}
                def unassign(self, endpoint):
                    if os.environ.get("FAKE_UNASSIGN_404") == "1":
                        raise _HTTPError(404)
                    self.active.discard(endpoint)
                def list_assignments(self):
                    if os.environ.get("FAKE_UNASSIGN_404") == "1":
                        return []
                    return [type("A", (), {"endpoint": ep})() for ep in self.active]
            """.utf8),
            to: colabPkg.appendingPathComponent("client.py"),
            permissions: 0o600
        )

        try AtomicFileStore.writeAtomically(
            Data("""
            import json, os
            class _FakeStore:
                def __init__(self, path):
                    self.path = path
                def _load(self):
                    if not os.path.exists(self.path):
                        return {}
                    with open(self.path, "r", encoding="utf-8") as fh:
                        return json.load(fh)
                def list(self):
                    return {k: type("S", (), {"endpoint": v})() for k, v in self._load().items()}
                def remove(self, name):
                    data = self._load()
                    data.pop(name, None)
                    with open(self.path, "w", encoding="utf-8") as fh:
                        json.dump(data, fh)
            class _State:
                def __init__(self):
                    self.config_path = None
                @property
                def store(self):
                    return _FakeStore(self.config_path)
                @property
                def client(self):
                    raise AssertionError("global active state.client must NOT be touched when --account-id is passed")
            state = _State()
            """.utf8),
            to: colabPkg.appendingPathComponent("common.py"),
            permissions: 0o600
        )

        let seededKeyring: [String: String] = [
            "google-colab-cli::oauth_token": #"{"token":"active-A","refresh_token":"rt-A","client_id":"cid-1"}"#,
            "dev.himalaya.colab.slot::acct-B": #"{"token":"old-B","refresh_token":"rt-B","client_id":"cid-1","expired":true}"#
        ]
        try AtomicFileStore.writeAtomically(try JSONEncoder().encode(seededKeyring), to: keyringFile, permissions: 0o600)
        try AtomicFileStore.writeAtomically(Data(#"{"stale-run":"ep-cross-1"}"#.utf8), to: localStateFile, permissions: 0o600)

        let baseEnv = [
            "PYTHONPATH": fakeSite.path,
            "FAKE_KEYRING_PATH": keyringFile.path
        ]

        // 1. Endpoint traversal and malformed/non-ID endpoints MUST be rejected fail-closed
        for badEndpoint in ["../other", "ep/123", "ep?foo=bar", "ep..bad", ".leading", "404", "endpoint"] {
            let badOut = await AsyncProcessRunner.run(
                executable: py,
                arguments: [
                    "-c", ColabPythonBridgeScripts.unassignEndpointBridge,
                    "--config", localStateFile.path,
                    "--endpoint", badEndpoint,
                    "--account-id", "acct-B"
                ],
                environment: baseEnv,
                timeout: .seconds(15)
            )
            #expect(badOut.exitCode == 2)
            #expect(badOut.stdout.contains("invalid_endpoint"))
        }
        let leadingDashOut = await AsyncProcessRunner.run(
            executable: py,
            arguments: [
                "-c", ColabPythonBridgeScripts.unassignEndpointBridge,
                "--config", localStateFile.path,
                "--endpoint=-leading",
                "--account-id", "acct-B"
            ],
            environment: baseEnv,
            timeout: .seconds(15)
        )
        #expect(leadingDashOut.exitCode == 2)
        #expect(leadingDashOut.stdout.contains("invalid_endpoint"))

        // 2. Cross-account unassign via --account-id acct-B leaves active slot acct-A untouched and refreshes acct-B slot
        let crossOut = await AsyncProcessRunner.run(
            executable: py,
            arguments: [
                "-c", ColabPythonBridgeScripts.unassignEndpointBridge,
                "--config", localStateFile.path,
                "--endpoint", "ep-cross-1",
                "--account-id", "acct-B"
            ],
            environment: baseEnv,
            timeout: .seconds(15)
        )
        #expect(crossOut.exitCode == 0)
        #expect(crossOut.stdout.contains("\"ok\":true"))
        #expect(crossOut.stdout.contains("\"verified_absent\":true"))
        #expect(crossOut.stdout.contains("\"pruned_local\":1"))
        let keyringAfter = try JSONDecoder().decode([String: String].self, from: AtomicFileStore.readData(at: keyringFile))
        #expect(keyringAfter["google-colab-cli::oauth_token"] == seededKeyring["google-colab-cli::oauth_token"])
        #expect(keyringAfter["dev.himalaya.colab.slot::acct-B"]?.contains("refreshed-access-B") == true)
        let localAfter = try JSONDecoder().decode([String: String].self, from: AtomicFileStore.readData(at: localStateFile))
        #expect(localAfter.isEmpty)

        // 3. HTTP 404 from backend MUST still prune local --config dead record
        try AtomicFileStore.writeAtomically(Data(#"{"dead-run":"ep-gone-404"}"#.utf8), to: localStateFile, permissions: 0o600)
        var env404 = baseEnv
        env404["FAKE_UNASSIGN_404"] = "1"
        let out404 = await AsyncProcessRunner.run(
            executable: py,
            arguments: [
                "-c", ColabPythonBridgeScripts.unassignEndpointBridge,
                "--config", localStateFile.path,
                "--endpoint", "ep-gone-404",
                "--account-id", "acct-B"
            ],
            environment: env404,
            timeout: .seconds(15)
        )
        #expect(out404.exitCode == 0)
        #expect(out404.stdout.contains("\"already_gone\":true"))
        #expect(out404.stdout.contains("\"pruned_local\":1"))
        let localAfter404 = try JSONDecoder().decode([String: String].self, from: AtomicFileStore.readData(at: localStateFile))
        #expect(localAfter404.isEmpty)

        // 3b. Single-process polling verification (--verify-timeout) MUST call client.unassign() ONCE even across multiple list_assignments retries
        let callLogFile = dir.appendingPathComponent("bridge-calls.log")
        let mockPollClientPy = """
        import os
        class _Assign:
            def __init__(self, endpoint):
                self.endpoint = endpoint
        class Prod:
            pass
        class Client:
            _poll_count = 0
            def __init__(self, prod, session):
                self.session = session
            def unassign(self, endpoint):
                with open(\(String(reflecting: callLogFile.path)), "a", encoding="utf-8") as fh:
                    fh.write(f"UNASSIGN:{endpoint}\\n")
            def list_assignments(self):
                with open(\(String(reflecting: callLogFile.path)), "a", encoding="utf-8") as fh:
                    fh.write("LIST\\n")
                Client._poll_count += 1
                if Client._poll_count < 3:
                    return [_Assign("ep-slow-stop")]
                return []
        """
        try AtomicFileStore.writeAtomically(
            Data(mockPollClientPy.utf8),
            to: fakeSite.appendingPathComponent("colab_cli/client.py"),
            permissions: 0o600
        )
        let pollBridgeOut = await AsyncProcessRunner.run(
            executable: py,
            arguments: [
                "-c", ColabPythonBridgeScripts.unassignEndpointBridge,
                "--config", localStateFile.path,
                "--endpoint", "ep-slow-stop",
                "--account-id", "acct-B",
                "--verify-timeout", "2.0",
                "--verify-poll-interval", "0.05"
            ],
            environment: baseEnv,
            timeout: .seconds(15)
        )
        #expect(pollBridgeOut.exitCode == 0)
        #expect(pollBridgeOut.stdout.contains("\"verified_absent\":true"))
        #expect(pollBridgeOut.stdout.contains("\"attempts\":3"))
        let bridgeCalls = String(decoding: try AtomicFileStore.readData(at: callLogFile), as: UTF8.self)
            .components(separatedBy: .newlines)
            .filter { !$0.isEmpty }
        #expect(bridgeCalls.filter { $0.hasPrefix("UNASSIGN:") }.count == 1)
        #expect(bridgeCalls.filter { $0 == "LIST" }.count == 3)

        // 4. PID-file stop script stops an isolated sleeper cleanly via os.kill(pid, SIGTERM)
        let pidFile = dir.appendingPathComponent("workload.pid")
        let sleeper = try StreamingProcessSession.launch(
            configuration: StreamingProcessConfiguration(
                executable: URL(fileURLWithPath: "/bin/sleep"),
                arguments: ["30"],
                enableStdin: false,
                timeout: .seconds(10)
            )
        )
        try AtomicFileStore.writeAtomically(Data("\(sleeper.pid)\n".utf8), to: pidFile, permissions: 0o600)
        let stopScript = ColabPythonBridgeScripts.remoteStopByPidFileScript(pidFilePath: pidFile.path, graceSeconds: 1.0)
        let stopOut = await AsyncProcessRunner.run(
            executable: py,
            arguments: ["-c", stopScript],
            timeout: .seconds(15)
        )
        #expect(stopOut.exitCode == 0)
        #expect(stopOut.stdout.contains("\"stopped\": true"))
        #expect(!FileManager.default.fileExists(atPath: pidFile.path))
        _ = await sleeper.waitUntilExited()
        #expect(await waitUntilPIDDead(sleeper.pid))
    }

    // MARK: - 6. ColabToolchainResolver & PySocks Fail-Closed for .socks5Only

    @Test("13. ColabToolchainResolver resolves CLI Python without billing calls and fails closed on missing PySocks under .socks5Only")
    func toolchainResolverAndSocks5OnlyFailClosed() async throws {
        let dir = try makeTempDir("toolchain")
        defer { try? FileManager.default.removeItem(at: dir) }

        let binDir = dir.appendingPathComponent("bin", isDirectory: true)
        try FileManager.default.createDirectory(at: binDir, withIntermediateDirectories: true)

        let billingSentinel = dir.appendingPathComponent("colab-was-executed")
        let fakePyNoSocks = binDir.appendingPathComponent("fake-python-no-socks")
        let fakePyWithSocks = dir.appendingPathComponent("py dir/fake-python-with-socks")
        try FileManager.default.createDirectory(at: fakePyWithSocks.deletingLastPathComponent(), withIntermediateDirectories: true)
        let fakeColab = binDir.appendingPathComponent("colab")
        let fakeCloudflared = binDir.appendingPathComponent("cloudflared")
        let probeCountFile = dir.appendingPathComponent("probe-invocations.txt")

        try writeExecutableScript(
            """
            #!/bin/sh
            if [ "$1" = "-c" ]; then
              echo "call" >> "\(probeCountFile.path)"
              printf '{"socks":false,"certifi":null}\\n'
              exit 0
            fi
            exit 0
            """,
            at: fakePyNoSocks
        )
        try writeExecutableScript(
            """
            #!/bin/sh
            if [ "$1" = "-c" ]; then
              echo "call" >> "\(probeCountFile.path)"
              printf '{"socks":true,"certifi":null}\\n'
              exit 0
            fi
            exit 0
            """,
            at: fakePyWithSocks
        )
        try writeExecutableScript(
            """
            #!\(fakePyNoSocks.path)
            # If colab itself were ever executed, create sentinel so test fails!
            import pathlib
            pathlib.Path("\(billingSentinel.path)").write_text("FAIL")
            """,
            at: fakeColab
        )
        try writeExecutableScript("#!/bin/sh\nexit 0\n", at: fakeCloudflared)

        let resolver = ColabToolchainResolver()
        let snapshotNoSocks = await resolver.resolve(
            searchPaths: [binDir],
            environment: ["PATH": binDir.path]
        )

        #expect(!FileManager.default.fileExists(atPath: billingSentinel.path))
        #expect(snapshotNoSocks.colabExecutableURL == fakeColab.standardizedFileURL)
        #expect(snapshotNoSocks.cliPythonURL == fakePyNoSocks.standardizedFileURL)
        #expect(snapshotNoSocks.pySocksAvailable == false)
        // Local cloudflared probing was removed: even with an executable on the search path the resolver never reports it.
        #expect(FileManager.default.isExecutableFile(atPath: fakeCloudflared.path))
        #expect(snapshotNoSocks.cloudflaredURL == nil)

        let callsAfterFirstResolve = String(decoding: try AtomicFileStore.readData(at: probeCountFile), as: UTF8.self)
            .components(separatedBy: .newlines)
            .filter { !$0.isEmpty }
            .count
        #expect(callsAfterFirstResolve == 1, "socks and certifi MUST be probed in one single Python invocation")

        // Repeated identical resolve MUST hit actor cache with zero subprocess spawns
        let snapshotCached = await resolver.resolve(
            searchPaths: [binDir],
            environment: ["PATH": binDir.path]
        )
        #expect(snapshotCached == snapshotNoSocks)
        let callsAfterCachedResolve = String(decoding: try AtomicFileStore.readData(at: probeCountFile), as: UTF8.self)
            .components(separatedBy: .newlines)
            .filter { !$0.isEmpty }
            .count
        #expect(callsAfterCachedResolve == 1, "Cache hit must invoke zero Python subprocesses")

        let socks5OnlyConfig = ProxyConfig(
            routingMode: .externalProxy,
            portMode: .socks5Only,
            host: "127.0.0.1",
            socksPort: 1080
        )
        #expect(throws: ColabToolchainValidationError.missingPySocksForSocks5Only(pythonPath: fakePyNoSocks.standardizedFileURL.path)) {
            try ColabToolchainResolver.validate(snapshot: snapshotNoSocks, for: socks5OnlyConfig)
        }

        // Mixed proxy mode does not require PySocks
        let mixedConfig = ProxyConfig(
            routingMode: .externalProxy,
            portMode: .mixed,
            host: "127.0.0.1",
            mixedPort: 7897
        )
        try ColabToolchainResolver.validate(snapshot: snapshotNoSocks, for: mixedConfig)

        // With PySocks present + double-quoted path with spaces in pip/uv `'''exec'` wrapper format!
        try writeExecutableScript(
            """
            #!/bin/sh
            '''exec' "\(fakePyWithSocks.path)" "$0" "$@"
            ' '''
            """,
            at: fakeColab
        )
        await resolver.invalidateCache()
        let snapshotWithSocks = await resolver.resolve(
            searchPaths: [binDir],
            environment: ["PATH": binDir.path]
        )
        #expect(snapshotWithSocks.cliPythonURL == fakePyWithSocks.standardizedFileURL)
        #expect(snapshotWithSocks.pySocksAvailable == true)
        try ColabToolchainResolver.validate(snapshot: snapshotWithSocks, for: socks5OnlyConfig)
    }

    @Test("14. ColabToolchainResolver probes certifi.where() in single JSON probe, accepts ancestor framework symlinks, and rejects leaf symlinks or traversal")
    func toolchainResolverCertifiProbeAndSymlinkValidation() async throws {
        let dir = try makeTempDir("toolchain-certifi")
        defer { try? FileManager.default.removeItem(at: dir) }

        let binDir = dir.appendingPathComponent("bin", isDirectory: true)
        try FileManager.default.createDirectory(at: binDir, withIntermediateDirectories: true)

        let validPem = dir.appendingPathComponent("cacert.pem")
        try Data("-----BEGIN CERTIFICATE-----\nMIIB\n-----END CERTIFICATE-----\n".utf8).write(to: validPem)

        let emptyPem = dir.appendingPathComponent("empty.pem")
        try Data().write(to: emptyPem)

        let symlinkPem = dir.appendingPathComponent("link-cacert.pem")
        try FileManager.default.createSymbolicLink(at: symlinkPem, withDestinationURL: validPem)

        // Simulate Homebrew / macOS Python.framework ancestor directory symlink (Versions/Current -> Versions/3.12)
        // containing a genuine regular PEM file at the leaf (must be ACCEPTED!).
        let versionsRoot = dir.appendingPathComponent("Python.framework/Versions", isDirectory: true)
        let realVersionCertDir = versionsRoot.appendingPathComponent("3.12/certifi", isDirectory: true)
        try FileManager.default.createDirectory(at: realVersionCertDir, withIntermediateDirectories: true)
        let realFrameworkPem = realVersionCertDir.appendingPathComponent("cacert.pem")
        try Data("-----BEGIN CERTIFICATE-----\nMIIB\n-----END CERTIFICATE-----\n".utf8).write(to: realFrameworkPem)
        let currentVersionLink = versionsRoot.appendingPathComponent("Current")
        try FileManager.default.createSymbolicLink(at: currentVersionLink, withDestinationURL: versionsRoot.appendingPathComponent("3.12", isDirectory: true))
        let ancestorSymlinkPem = currentVersionLink.appendingPathComponent("certifi/cacert.pem")

        let fakePy = binDir.appendingPathComponent("fake-python-certifi")
        let fakeColab = binDir.appendingPathComponent("colab")

        try writeExecutableScript(
            """
            #!/bin/sh
            if [ "$1" = "-c" ]; then
              printf '{"socks":true,"certifi":"%s"}\\n' "$FAKE_CERTIFI_OUT"
              exit 0
            fi
            exit 0
            """,
            at: fakePy
        )
        try writeExecutableScript("#!\(fakePy.path)\n", at: fakeColab)

        let resolver = ColabToolchainResolver()

        // Valid regular non-empty PEM -> accepted
        let validSnap = await resolver.resolve(
            searchPaths: [binDir],
            environment: ["PATH": binDir.path, "FAKE_CERTIFI_OUT": validPem.path]
        )
        #expect(validSnap.certifiBundlePath == validPem.standardizedFileURL.path)

        // Regular leaf PEM under ancestor directory symlink (Homebrew/Framework) -> accepted
        await resolver.invalidateCache()
        let frameworkSnap = await resolver.resolve(
            searchPaths: [binDir],
            environment: ["PATH": binDir.path, "FAKE_CERTIFI_OUT": ancestorSymlinkPem.path]
        )
        #expect(frameworkSnap.certifiBundlePath == ancestorSymlinkPem.path)

        // Leaf symlink PEM -> fail-closed nil
        await resolver.invalidateCache()
        let symlinkSnap = await resolver.resolve(
            searchPaths: [binDir],
            environment: ["PATH": binDir.path, "FAKE_CERTIFI_OUT": symlinkPem.path]
        )
        #expect(symlinkSnap.certifiBundlePath == nil)

        // Empty PEM, missing path, and `..` traversal -> fail-closed nil
        #expect(ColabToolchainResolver.validateCertifiBundlePath(emptyPem.path) == nil)
        #expect(ColabToolchainResolver.validateCertifiBundlePath(dir.appendingPathComponent("missing.pem").path) == nil)
        #expect(ColabToolchainResolver.validateCertifiBundlePath("\(dir.path)/../cacert.pem") == nil)
        #expect(ColabToolchainResolver.validateCertifiBundlePath("relative/cacert.pem") == nil)
    }

    @Test("15. StreamingProcessSession clears SIGTERM mask, emits ConnectTimeout SSH args, escapes grandchild FD hold on terminate, and leaks zero FDs per branch")
    func streamingProcessSignalMaskAndZeroFDLeak() async throws {
        func countOpenFDs() -> Int {
            (try? FileManager.default.contentsOfDirectory(atPath: "/dev/fd").count) ?? -1
        }

        // 0. OpenSSHTunnelCommandBuilder includes ConnectTimeout
        let sshArgs = try OpenSSHTunnelCommandBuilder.buildArguments(
            spec: OpenSSHTunnelSpec(
                localPort: 18080,
                remotePort: 8000,
                proxyCommand: "echo noop",
                connectTimeoutSeconds: 12
            )
        )
        #expect(sshArgs.contains("ConnectTimeout=12"))

        // 1. Verify child receives SIGTERM gracefully (unmasked) well before SIGKILL escalation
        let trapScript = """
        trap 'echo CAUGHT_SIGTERM; exit 0' TERM
        echo READY
        while true; do sleep 0.1; done
        """
        let session = try StreamingProcessSession.launch(
            configuration: StreamingProcessConfiguration(
                executable: URL(fileURLWithPath: "/bin/sh"),
                arguments: ["-c", trapScript],
                enableStdin: false,
                timeout: .seconds(15)
            )
        )
        var sawReady = false
        var sawCaughtSigterm = false
        for await event in session.events {
            switch event {
            case .stdoutLine(let line):
                if line == "READY" {
                    sawReady = true
                    session.terminate(gracePeriodMs: 1_500)
                } else if line == "CAUGHT_SIGTERM" {
                    sawCaughtSigterm = true
                }
            case .stderrLine, .exited:
                break
            }
        }
        #expect(sawReady)
        #expect(sawCaughtSigterm, "Child must inherit unmasked SIGTERM via POSIX_SPAWN_SETSIGMASK")

        // 1b. Grandchild FD-holding child terminated cleanly MUST wake Darwin.poll without permanent block
        let grandchildScript = """
        sleep 20 &
        echo CHILD_READY
        while true; do sleep 0.1; done
        """
        let gcStarted = ContinuousClock.now
        let gcSession = try StreamingProcessSession.launch(
            configuration: StreamingProcessConfiguration(
                executable: URL(fileURLWithPath: "/bin/sh"),
                arguments: ["-c", grandchildScript],
                enableStdin: true,
                timeout: .seconds(15)
            )
        )
        for await event in gcSession.events {
            if case .stdoutLine(let line) = event, line == "CHILD_READY" {
                gcSession.terminate(gracePeriodMs: 60)
            }
        }
        let gcExit = await gcSession.waitUntilExited()
        #expect(gcExit.cancelled)
        #expect(ContinuousClock.now - gcStarted < .seconds(3), "Grandchild FD holder must not stall waitUntilExited")

        // 2. Verify zero FD leak per branch across normal, timeout, terminate, and grandchild terminate runs.
        // Warm up normal, timeout (initializes one-time os.Logger/diagnosticd FDs), and terminate paths before sampling baseline.
        let warmupNormal = try StreamingProcessSession.launch(
            configuration: StreamingProcessConfiguration(
                executable: URL(fileURLWithPath: "/bin/echo"),
                arguments: ["warm"],
                enableStdin: true
            )
        )
        _ = await warmupNormal.waitUntilExited()

        let warmupTimeout = try StreamingProcessSession.launch(
            configuration: StreamingProcessConfiguration(
                executable: URL(fileURLWithPath: "/bin/sleep"),
                arguments: ["5"],
                enableStdin: true,
                timeout: .milliseconds(15)
            )
        )
        _ = await warmupTimeout.waitUntilExited()

        let warmupTerminate = try StreamingProcessSession.launch(
            configuration: StreamingProcessConfiguration(
                executable: URL(fileURLWithPath: "/bin/sleep"),
                arguments: ["5"],
                enableStdin: true
            )
        )
        warmupTerminate.terminate(gracePeriodMs: 50)
        _ = await warmupTerminate.waitUntilExited()
        try await Task.sleep(for: .milliseconds(50))

        let baselineFDs = countOpenFDs()
        #expect(baselineFDs > 0)

        // Branch A: 12 normal exits
        for idx in 0..<12 {
            let s = try StreamingProcessSession.launch(
                configuration: StreamingProcessConfiguration(
                    executable: URL(fileURLWithPath: "/bin/echo"),
                    arguments: ["ok-\(idx)"],
                    enableStdin: true
                )
            )
            try? s.writeStdinLine("ping")
            s.closeStdin()
            _ = await s.waitUntilExited()
        }
        try await Task.sleep(for: .milliseconds(50))
        let fdsAfterNormal = countOpenFDs()
        #expect(fdsAfterNormal <= baselineFDs + 4, "Normal branch leaked FDs (baseline=\(baselineFDs), after=\(fdsAfterNormal))")

        // Branch B: 12 timeout exits
        for _ in 0..<12 {
            let s = try StreamingProcessSession.launch(
                configuration: StreamingProcessConfiguration(
                    executable: URL(fileURLWithPath: "/bin/sleep"),
                    arguments: ["10"],
                    enableStdin: true,
                    timeout: .milliseconds(30)
                )
            )
            _ = await s.waitUntilExited()
        }
        try await Task.sleep(for: .milliseconds(50))
        let fdsAfterTimeout = countOpenFDs()
        #expect(fdsAfterTimeout <= baselineFDs + 4, "Timeout branch leaked FDs (baseline=\(baselineFDs), after=\(fdsAfterTimeout))")

        // Branch C: 12 explicit terminates (including grandchild FD holders)
        for idx in 0..<12 {
            let s = try StreamingProcessSession.launch(
                configuration: StreamingProcessConfiguration(
                    executable: URL(fileURLWithPath: "/bin/sh"),
                    arguments: ["-c", idx.isMultiple(of: 2) ? "sleep 10 & sleep 10" : "sleep 10"],
                    enableStdin: true
                )
            )
            s.terminate(gracePeriodMs: 40)
            _ = await s.waitUntilExited()
        }
        try await Task.sleep(for: .milliseconds(80))
        let fdsAfterTerminate = countOpenFDs()
        #expect(fdsAfterTerminate <= baselineFDs + 4, "Terminate branch leaked FDs (baseline=\(baselineFDs), after=\(fdsAfterTerminate))")
    }

    @Test("16. Phase 1 HA: OpenSSH ServerAliveInterval=5/CountMax=2, proxy_guard SO_KEEPALIVE without ping_interval, State.prune_session no-op, keyring exit 4 vs assign exit 3, and network RefreshError -> proxy_offline")
    func phase1ProxyGuardKeepalivePruneSealAndNetworkRefreshError() async throws {
        // 1. OpenSSH tunnel & exec defaults tightened to 5s × 2 = 10s
        let tunnelSpec = OpenSSHTunnelSpec(localPort: 8000, remotePort: 8000, proxyCommand: "echo hi")
        #expect(tunnelSpec.serverAliveIntervalSeconds == 5)
        #expect(tunnelSpec.serverAliveCountMax == 2)
        let tunnelArgs = try OpenSSHTunnelCommandBuilder.buildArguments(spec: tunnelSpec)
        #expect(tunnelArgs.contains("ServerAliveInterval=5"))
        #expect(tunnelArgs.contains("ServerAliveCountMax=2"))

        let execSpec = OpenSSHExecSpec(proxyCommand: "echo hi", remoteCommand: "true")
        #expect(execSpec.serverAliveIntervalSeconds == 5)
        #expect(execSpec.serverAliveCountMax == 2)
        let execArgs = try OpenSSHTunnelCommandBuilder.buildExecArguments(spec: execSpec)
        #expect(execArgs.contains("ServerAliveInterval=5"))
        #expect(execArgs.contains("ServerAliveCountMax=2"))

        let dir = try makeTempDir("phase1-proxy-guard")
        defer { try? FileManager.default.removeItem(at: dir) }
        let py = try python3URL()

        // 2. proxy_guard.py real Python sandbox:
        //    - SO_KEEPALIVE injected into websocket.WebSocket.connect sockopt, NEVER passing ping_interval/ping_timeout
        //    - State.prune_session & common.state.prune_session sealed to no-op (state dict preserved on 404/401)
        //    - Keyring read exception exits 4 with [himalaya-keyring-error] (distinct from Client.assign exit 3)
        let siteDir = dir.appendingPathComponent("site", isDirectory: true)
        let colabDir = siteDir.appendingPathComponent("colab_cli", isDirectory: true)
        try FileManager.default.createDirectory(at: colabDir, withIntermediateDirectories: true)
        try AtomicFileStore.writeAtomically(Data("".utf8), to: colabDir.appendingPathComponent("__init__.py"), permissions: 0o600)
        try AtomicFileStore.writeAtomically(
            Data("""
            class Client:
                def assign(self, *args, **kwargs):
                    return "UNBLOCKED"
            """.utf8),
            to: colabDir.appendingPathComponent("client.py"),
            permissions: 0o600
        )
        try AtomicFileStore.writeAtomically(
            Data("""
            SESSIONS = {"my-gpu": {"endpoint": "m-s-alive-1"}}
            class State:
                def prune_session(self, name):
                    SESSIONS.pop(name, None)
                    raise AssertionError("State.prune_session should have been sealed to no-op")
            state = State()
            """.utf8),
            to: colabDir.appendingPathComponent("common.py"),
            permissions: 0o600
        )
        try AtomicFileStore.writeAtomically(
            Data("""
            class WebSocket:
                def connect(self, url, **opts):
                    if "ping_interval" in opts or "ping_timeout" in opts:
                        raise TypeError("WebSocket.connect() got an unexpected keyword argument 'ping_interval'")
                    return {"url": url, "opts": opts}
            """.utf8),
            to: siteDir.appendingPathComponent("websocket.py"),
            permissions: 0o600
        )
        try AtomicFileStore.writeAtomically(
            Data("""
            import os
            def get_password(svc, user):
                if os.environ.get("SIMULATE_KEYRING_BOOM") == "1":
                    raise RuntimeError("keychain locked")
                if svc == "dev.himalaya.colab.slot" and user == "acct-ok":
                    return '{"token":"t","refresh_token":"r","client_id":"c"}'
                return None
            def set_password(svc, user, val): pass
            def delete_password(svc, user): pass
            """.utf8),
            to: siteDir.appendingPathComponent("keyring.py"),
            permissions: 0o600
        )
        try AtomicFileStore.writeAtomically(
            Data("""
            import json, socket, websocket
            import colab_cli.common as common
            def main():
                # Trigger prune_session on both instance and fresh State() — must be no-op!
                common.state.prune_session("my-gpu")
                common.State().prune_session("my-gpu")
                assert "my-gpu" in common.SESSIONS, "prune_session wiped session!"
                ws = websocket.WebSocket()
                r1 = ws.connect("wss://colab.example/tun")
                r2 = ws.connect("wss://colab.example/tun", sockopt=[(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)])
                print(json.dumps({
                    "sessions_preserved": "my-gpu" in common.SESSIONS,
                    "r1_suppress_origin": r1["opts"].get("suppress_origin"),
                    "r1_sockopt": r1["opts"].get("sockopt"),
                    "r1_has_ping": ("ping_interval" in r1["opts"]) or ("ping_timeout" in r1["opts"]),
                    "r2_sockopt": r2["opts"].get("sockopt"),
                    "sol_socket": socket.SOL_SOCKET,
                    "so_keepalive": socket.SO_KEEPALIVE,
                }))
            """.utf8),
            to: colabDir.appendingPathComponent("cli.py"),
            permissions: 0o600
        )

        let guardRun = await AsyncProcessRunner.run(
            executable: py,
            arguments: ["-c", ColabPythonBridgeScripts.proxyGuard, "--himalaya-account-id", "acct-ok", "exec", "-s", "my-gpu"],
            environment: ["PYTHONPATH": siteDir.path],
            timeout: .seconds(15)
        )
        #expect(guardRun.exitCode == 0, "proxy_guard failed: \(guardRun.stderr)")
        let guardData = try #require(guardRun.stdout.trimmingCharacters(in: .whitespacesAndNewlines).data(using: .utf8))
        let guardJSON = try #require(try JSONSerialization.jsonObject(with: guardData) as? [String: Any])
        #expect(guardJSON["sessions_preserved"] as? Bool == true)
        #expect(guardJSON["r1_suppress_origin"] as? Bool == true)
        #expect(guardJSON["r1_has_ping"] as? Bool == false)
        let solSocket = try #require((guardJSON["sol_socket"] as? NSNumber)?.intValue)
        let soKeepalive = try #require((guardJSON["so_keepalive"] as? NSNumber)?.intValue)
        let r1Sockopt = try #require(guardJSON["r1_sockopt"] as? [[Int]])
        let r2Sockopt = try #require(guardJSON["r2_sockopt"] as? [[Int]])
        #expect(r1Sockopt.contains([solSocket, soKeepalive, 1]))
        #expect(r2Sockopt.contains([solSocket, soKeepalive, 1]))
        #expect(r2Sockopt.count == 2)

        // Keyring exception exits 4 with [himalaya-keyring-error] (never exit 3)
        let keyringBoom = await AsyncProcessRunner.run(
            executable: py,
            arguments: ["-c", ColabPythonBridgeScripts.proxyGuard, "--himalaya-account-id", "acct-ok", "exec", "-s", "my-gpu"],
            environment: ["PYTHONPATH": siteDir.path, "SIMULATE_KEYRING_BOOM": "1"],
            timeout: .seconds(15)
        )
        #expect(keyringBoom.exitCode == 4)
        #expect(keyringBoom.stderr.contains("[himalaya-keyring-error]"))
        #expect(!keyringBoom.stderr.contains("[himalaya-proxy-guard]"))

        // 3. colabAssignWorker distinguishes network-caused RefreshError (-> proxy_offline) from revoked OAuth RefreshError (-> oauth_authorization_required)
        let workerEval = await AsyncProcessRunner.run(
            executable: py,
            arguments: [
                "-c",
                """
                import ast, sys
                src = sys.argv[1]
                tree = ast.parse(src)
                ns = {}
                exec(compile(ast.Module(body=[n for n in tree.body if not isinstance(n, ast.If)], type_ignores=[]), "<worker>", "exec"), ns, ns)
                class RefreshError(Exception): pass
                class ProxyError(Exception): pass
                class ConnectionError(Exception): pass
                # Network-caused RefreshError (chained ProxyError / ConnectionError / URLError / timeout)
                e1 = RefreshError("Unable to refresh token")
                e1.__cause__ = ProxyError("Cannot connect to proxy 127.0.0.1:7890")
                p1 = ns["_err_pl"]("r1", "sessions", e1)
                assert p1.get("error_code") == "proxy_offline", f"Expected proxy_offline, got {p1}"
                assert p1.get("is_proxy_error") is True, f"Expected is_proxy_error=True, got {p1}"
                assert p1.get("status_code") is None, f"Expected status_code=None, got {p1}"

                e2 = RefreshError(ConnectionError("Connection refused"))
                p2 = ns["_err_pl"]("r2", "usage", e2)
                assert p2.get("error_code") == "proxy_offline", f"Expected proxy_offline for arg-wrapped ConnectionError, got {p2}"

                # Genuine OAuth revocation RefreshError MUST still map to oauth_authorization_required
                e3 = RefreshError("invalid_grant: Token has been expired or revoked.")
                p3 = ns["_err_pl"]("r3", "sessions", e3)
                assert p3.get("error_code") == "oauth_authorization_required", f"Expected oauth_authorization_required, got {p3}"
                assert p3.get("status_code") == 401

                # colabAssignWorker seals State.prune_session to no-op and serializes proxy token + expiry when requested
                import types
                pruned = []
                class _FakeState:
                    def prune_session(self, name):
                        pruned.append(name)
                fake_common = types.ModuleType("colab_cli.common")
                fake_common.State = _FakeState
                fake_common.state = _FakeState()
                sys.modules["colab_cli.common"] = fake_common
                ns["_seal_prune_session"]()
                fake_common.state.prune_session("live-gpu")
                _FakeState().prune_session("live-gpu-2")
                assert pruned == [], f"colabAssignWorker failed to seal prune_session: {pruned}"

                from datetime import datetime, timezone
                class _RPI:
                    token = "fresh-proxy-tok"
                    url = "https://rt-us.example"
                    def expires_at(self):
                        return datetime(2026, 12, 12, 12, 0, 0, tzinfo=timezone.utc)
                class _Assign:
                    endpoint = "m-s-tok-1"
                    accelerator = "A100"
                    variant = "GPU"
                    machine_shape = "HIGH_RAM"
                    runtime_proxy_info = _RPI()
                class _Shape:
                    class STANDARD:
                        name = "STANDARD"
                ser = ns["_ser_assign"](_Assign(), _Shape, include_token=True)
                assert ser["runtime_proxy_token"] == "fresh-proxy-tok", f"Expected token in _ser_assign: {ser}"
                assert ser["token_expires_at_iso"] == "2026-12-12T12:00:00+00:00", f"Expected expiry ISO: {ser}"
                print("WORKER_REFRESH_CLASSIFICATION_OK")
                """,
                ColabPythonBridgeScripts.colabAssignWorker
            ],
            timeout: .seconds(15)
        )
        #expect(workerEval.exitCode == 0, "worker refresh classification failed: \(workerEval.stderr)")
        #expect(workerEval.stdout.contains("WORKER_REFRESH_CLASSIFICATION_OK"))
    }

    @Test("17. High-frequency concurrent cancellation of AsyncProcessRunner, StreamingProcessSession, and ProxyHealthProbe triggers zero SIGPIPE and satisfies POSIX F_SETNOSIGPIPE/SO_NOSIGPIPE/SIG_IGN contracts")
    func concurrentCancellationZeroSigpipeAndSourceContracts() async throws {
        // 1. High-frequency concurrent cancellation race on AsyncProcessRunner (24 tasks):
        //    Mixes tasks whose children exit right around killEscalationGraceMs (~200ms) with
        //    long-sleeping / grandchild-holding children cancelled at staggered jitter delays so
        //    startPipeDrain teardown races directly with terminateProcessGroup's wakeWriteFD write.
        let runnerStarted = ContinuousClock.now
        let runnerResults: [(index: Int, longSleeper: Bool, exitCode: Int32)] = await withTaskGroup(
            of: (Int, Bool, Int32).self
        ) { group in
            for idx in 0..<24 {
                let isLongSleeper = idx >= 12
                group.addTask {
                    let script: String
                    if isLongSleeper {
                        script = idx.isMultiple(of: 2) ? "sleep 5 & sleep 5" : "sleep 5"
                    } else {
                        // Terminate right around killEscalationGraceMs (~200ms) so startPipeDrain
                        // teardown collides with terminateProcessGroup's wakeWriteFD write.
                        script = "trap 'sleep 0.19; exit 0' TERM; while true; do sleep 0.02; done"
                    }
                    let task = Task {
                        await AsyncProcessRunner.run(
                            executable: URL(fileURLWithPath: "/bin/sh"),
                            arguments: ["-c", script],
                            timeout: .seconds(5)
                        )
                    }
                    try? await Task.sleep(for: .milliseconds(Int64((idx % 8) * 4)))
                    task.cancel()
                    let output = await task.value
                    return (idx, isLongSleeper, output.exitCode)
                }
            }
            var collected: [(Int, Bool, Int32)] = []
            for await item in group {
                collected.append(item)
            }
            return collected
        }
        #expect(runnerResults.count == 24)
        #expect(ContinuousClock.now - runnerStarted < .seconds(8), "AsyncProcessRunner concurrent cancellation must converge in bounded time")
        for item in runnerResults where item.longSleeper {
            #expect(item.exitCode == -1, "Cancelled long-sleeping AsyncProcessRunner task #\(item.index) must report exitCode -1")
        }

        // 2. High-frequency concurrent cancellation & termination race on StreamingProcessSession (24 sessions):
        //    Stresses wakePollLoopLocked vs startPipeDrain exit, concurrent stdin writes, and Task cancellation.
        let streamingStarted = ContinuousClock.now
        let streamingResults: [StreamingProcessExitResult] = try await withThrowingTaskGroup(
            of: StreamingProcessExitResult.self
        ) { group in
            for idx in 0..<24 {
                group.addTask {
                    switch idx % 3 {
                    case 0:
                        // Exit races directly with terminate(gracePeriodMs: 50) SIGKILL/wake escalation.
                        let session = try StreamingProcessSession.launch(
                            configuration: StreamingProcessConfiguration(
                                executable: URL(fileURLWithPath: "/bin/sh"),
                                arguments: ["-c", "trap 'sleep 0.05; exit 0' TERM; while true; do sleep 0.01; done"],
                                enableStdin: true,
                                timeout: .seconds(5)
                            )
                        )
                        try? await Task.sleep(for: .milliseconds(Int64((idx % 5) * 3)))
                        session.terminate(gracePeriodMs: 50)
                        try? session.writeStdinLine("race-\(idx)")
                        return await session.waitUntilExited()
                    case 1:
                        // Task cancellation on waitUntilExited with grandchild holding stdout/stderr.
                        let session = try StreamingProcessSession.launch(
                            configuration: StreamingProcessConfiguration(
                                executable: URL(fileURLWithPath: "/bin/sh"),
                                arguments: ["-c", "sleep 5 & sleep 5"],
                                enableStdin: true,
                                timeout: .seconds(5)
                            )
                        )
                        let waiter = Task {
                            await session.waitUntilExited()
                        }
                        try? await Task.sleep(for: .milliseconds(Int64((idx % 6) * 3)))
                        waiter.cancel()
                        return await waiter.value
                    default:
                        // Fast natural exit racing against terminate() and killImmediately().
                        let session = try StreamingProcessSession.launch(
                            configuration: StreamingProcessConfiguration(
                                executable: URL(fileURLWithPath: "/bin/sh"),
                                arguments: ["-c", "sleep 0.02"],
                                enableStdin: true,
                                timeout: .seconds(5)
                            )
                        )
                        try? await Task.sleep(for: .milliseconds(Int64((idx % 5) * 4)))
                        session.terminate(gracePeriodMs: 50)
                        session.killImmediately()
                        try? session.writeStdinLine("late-\(idx)")
                        return await session.waitUntilExited()
                    }
                }
            }
            var collected: [StreamingProcessExitResult] = []
            for try await res in group {
                collected.append(res)
            }
            return collected
        }
        #expect(streamingResults.count == 24)
        #expect(ContinuousClock.now - streamingStarted < .seconds(8), "StreamingProcessSession concurrent cancellation must converge in bounded time")

        // 3. High-frequency concurrent cancellation race on ProxyHealthProbe (20 probes against silent loopback socket):
        let listenFD = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        #expect(listenFD >= 0)
        defer { if listenFD >= 0 { _ = Darwin.close(listenFD) } }
        var reuse: Int32 = 1
        _ = setsockopt(listenFD, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        var sin = sockaddr_in()
        sin.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        sin.sin_family = sa_family_t(AF_INET)
        sin.sin_port = 0
        sin.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bindRC = withUnsafePointer(to: &sin) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.bind(listenFD, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        #expect(bindRC == 0)
        #expect(Darwin.listen(listenFD, 64) == 0)
        var bound = sockaddr_in()
        var boundLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameRC = withUnsafeMutablePointer(to: &bound) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.getsockname(listenFD, sa, &boundLen)
            }
        }
        #expect(nameRC == 0)
        let silentPort = Int(UInt16(bigEndian: bound.sin_port))
        #expect(silentPort > 0)

        let probeStarted = ContinuousClock.now
        let probeCompletedCount = await withTaskGroup(of: Bool.self) { group in
            for idx in 0..<20 {
                group.addTask {
                    if idx.isMultiple(of: 2) {
                        let task = Task {
                            await ProxyHealthProbe.probeSocks5(host: "127.0.0.1", port: silentPort, timeoutMs: 2_000)
                        }
                        try? await Task.sleep(for: .milliseconds(Int64(idx % 10)))
                        task.cancel()
                        let outcome = await task.value
                        return outcome == .unreachable
                    } else {
                        let task = Task {
                            await ProxyHealthProbe.probeHTTPProxy(host: "127.0.0.1", port: silentPort, timeoutMs: 2_000)
                        }
                        try? await Task.sleep(for: .milliseconds(Int64(idx % 10)))
                        task.cancel()
                        let reachable = await task.value
                        return !reachable
                    }
                }
            }
            var okCount = 0
            for await ok in group where ok {
                okCount += 1
            }
            return okCount
        }
        #expect(probeCompletedCount == 20)
        #expect(ContinuousClock.now - probeStarted < .seconds(5), "ProxyHealthProbe concurrent cancellation must converge in bounded time")

        // 4. Anti-regression POSIX SIGPIPE source-contract assertions (anti-vacuous-truth):
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()

        func activeCode(at relativePath: String) throws -> String {
            let url = repoRoot.appendingPathComponent(relativePath)
            let raw = try String(contentsOf: url, encoding: .utf8)
            #expect(!raw.isEmpty, "Expected non-empty source file at \(relativePath)")
            return raw
                .components(separatedBy: .newlines)
                .filter { line in
                    let t = line.trimmingCharacters(in: .whitespaces)
                    return !t.isEmpty && !t.hasPrefix("//") && !t.hasPrefix("/*") && !t.hasPrefix("*")
                }
                .joined(separator: "\n")
        }

        let streamingSrc = try activeCode(at: "Sources/HimalayaInfra/Process/StreamingProcessSession.swift")
        #expect(streamingSrc.contains("fcntl(inFDs[1], F_SETNOSIGPIPE, 1)"))
        #expect(streamingSrc.contains("POSIX_SPAWN_SETSIGDEF"))
        #expect(streamingSrc.contains("DispatchSource.makeProcessSource("), "StreamingProcessSession must use event-driven DispatchSource.makeProcessSource instead of blocking waitpid")
        #expect(streamingSrc.contains("DispatchSource.makeReadSource("), "StreamingProcessSession must use event-driven DispatchSource.makeReadSource instead of blocking Darwin.poll")
        #expect(streamingSrc.contains("timerQueue"), "StreamingProcessSession must isolate timeout/SIGKILL escalation onto dedicated timerQueue")
        #expect(!streamingSrc.contains("Darwin.poll("), "StreamingProcessSession must not pin GCD threads in blocking Darwin.poll loops")
        #expect(!streamingSrc.contains("waitpid(pid, &status, 0)"), "StreamingProcessSession must not pin GCD threads in blocking waitpid(..., 0)")

        let runnerSrc = try activeCode(at: "Sources/HimalayaInfra/Storage/AsyncProcessRunner.swift")
        #expect(runnerSrc.contains("fcntl(wakeFDs[1], F_SETNOSIGPIPE, 1)"))
        #expect(runnerSrc.contains("POSIX_SPAWN_SETSIGDEF"))
        let runnerDrainRange = try #require(runnerSrc.range(of: "private static func startPipeDrain("))
        let runnerDrainWindow = String(runnerSrc[runnerDrainRange.lowerBound...].prefix(900))
        #expect(!runnerDrainWindow.contains("closeFDIfValid(wakeReadFD)"), "AsyncProcessRunner.startPipeDrain must close wakeReadFD under state lock after wakeWriteFD")
        let rWriteClose = try #require(runnerDrainWindow.range(of: "Darwin.close(st.wakeWriteFD)"))
        let rReadClose = try #require(runnerDrainWindow.range(of: "Darwin.close(st.wakeReadFD)"))
        #expect(rWriteClose.lowerBound < rReadClose.lowerBound, "AsyncProcessRunner must close wakeWriteFD before wakeReadFD")

        let probeSrc = try activeCode(at: "Sources/HimalayaInfra/Proxy/ProxyHealthProbe.swift")
        #expect(probeSrc.contains("fcntl(fds[1], F_SETNOSIGPIPE, 1)"))
        #expect(probeSrc.contains("SO_NOSIGPIPE"))

        let mainSrc = try activeCode(at: "Sources/HimalayaLauncher/HimalayaMain.swift")
        #expect(mainSrc.contains("Darwin.signal(SIGPIPE, SIG_IGN)"))

        let updaterTestSrc = try activeCode(at: "Tests/HimalayaPropertyTests/UpdaterContractTests.swift")
        let acceptRange = try #require(updaterTestSrc.range(of: "func acceptWithTimeout"))
        let acceptWindow = String(updaterTestSrc[acceptRange.lowerBound...].prefix(600))
        #expect(acceptWindow.contains("SO_NOSIGPIPE"), "acceptWithTimeout must mark accepted sockets with SO_NOSIGPIPE")

        // Global anti-regression scan across Sources/: every file that creates a Darwin.pipe and calls Darwin.write must set F_SETNOSIGPIPE.
        let sourcesDir = repoRoot.appendingPathComponent("Sources").resolvingSymlinksInPath()
        let enumerator = FileManager.default.enumerator(
            at: sourcesDir,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        )
        var scannedSwiftFiles = 0
        var pipeWriterFiles: [String] = []
        while let fileURL = enumerator?.nextObject() as? URL {
            guard fileURL.pathExtension == "swift" else { continue }
            scannedSwiftFiles += 1
            let relPath = fileURL.path.replacingOccurrences(of: repoRoot.resolvingSymlinksInPath().path + "/", with: "")
            let code = try activeCode(at: relPath)
            if code.contains("Darwin.pipe(") && code.contains("Darwin.write(") {
                pipeWriterFiles.append(relPath)
                #expect(code.contains("F_SETNOSIGPIPE"), "POSIX pipe writer \(relPath) must set F_SETNOSIGPIPE on write end")
            }
        }
        #expect(scannedSwiftFiles >= 20, "Anti-vacuous-truth guard: expected >= 20 Swift files under Sources/")
        #expect(pipeWriterFiles.count >= 3, "Anti-vacuous-truth guard: expected >= 3 POSIX pipe writer files under Sources/, found \(pipeWriterFiles)")
    }

    @Test("19. StreamingProcessSession DispatchSource engine: 15 concurrent persistent children pin minimal threads and leak 0 FDs")
    func streamingProcessDispatchSourceConcurrencyAndZeroFDLeak() async throws {
        func countOpenFDs() -> Int {
            (try? FileManager.default.contentsOfDirectory(atPath: "/dev/fd").count) ?? -1
        }
        func activeMachThreadCount() -> Int {
            var threadList: thread_act_array_t?
            var threadCount: mach_msg_type_number_t = 0
            let kr = task_threads(mach_task_self_, &threadList, &threadCount)
            guard kr == KERN_SUCCESS else { return -1 }
            if let threadList {
                for idx in 0..<Int(threadCount) {
                    mach_port_deallocate(mach_task_self_, threadList[idx])
                }
                let size = vm_size_t(Int(threadCount) * MemoryLayout<thread_t>.stride)
                vm_deallocate(mach_task_self_, vm_address_t(bitPattern: threadList), size)
            }
            return Int(threadCount)
        }

        // Warm up DispatchSource ioQueue/timerQueue once before capturing baseline thread & FD counts.
        let warmup = try StreamingProcessSession.launch(
            configuration: StreamingProcessConfiguration(
                executable: URL(fileURLWithPath: "/bin/echo"),
                arguments: ["warmup"],
                enableStdin: false,
                timeout: .seconds(5)
            )
        )
        let warmupExit = await warmup.waitUntilExited()
        #expect(warmupExit.exitCode == 0)

        let baselineFDs = countOpenFDs()
        let baselineThreads = activeMachThreadCount()
        #expect(baselineFDs > 0)
        #expect(baselineThreads > 0)

        // Launch 15 persistent `/bin/cat` children simultaneously (old poll+waitpid engine pinned +30 GCD threads).
        let childCount = 15
        var sessions: [StreamingProcessSession] = []
        sessions.reserveCapacity(childCount)
        for _ in 0..<childCount {
            let sess = try StreamingProcessSession.launch(
                configuration: StreamingProcessConfiguration(
                    executable: URL(fileURLWithPath: "/bin/cat"),
                    arguments: [],
                    enableStdin: true,
                    timeout: nil
                )
            )
            sessions.append(sess)
        }

        // Write a distinct ping line to every child and verify every child streams it back live over DispatchSourceRead.
        let echoedCount = await withTaskGroup(of: Bool.self, returning: Int.self) { group in
            for (idx, sess) in sessions.enumerated() {
                group.addTask {
                    let marker = "ping-\(idx)"
                    do {
                        try sess.writeStdinLine(marker)
                    } catch {
                        return false
                    }
                    for await ev in sess.events {
                        if case .stdoutLine(let line) = ev, line == marker {
                            return true
                        }
                        if case .exited = ev {
                            return false
                        }
                    }
                    return false
                }
            }
            var ok = 0
            for await matched in group where matched { ok += 1 }
            return ok
        }
        #expect(echoedCount == childCount, "All 15 persistent children must stream live stdout via DispatchSourceRead")

        // Measure live thread growth while all 15 persistent children remain running simultaneously.
        let peakThreads = activeMachThreadCount()
        let threadDelta = peakThreads - baselineThreads
        #expect(
            threadDelta <= 8,
            "15 concurrent persistent StreamingProcessSessions must not pin 2 threads/process (baseline=\(baselineThreads), peak=\(peakThreads), delta=\(threadDelta))"
        )

        // Close stdin on all 15 children and await clean exit via DispatchSourceProcess + DispatchSourceRead cancel handlers.
        for sess in sessions {
            sess.closeStdin()
        }
        let exitCodes = await withTaskGroup(of: Int32.self, returning: [Int32].self) { group in
            for sess in sessions {
                group.addTask { await sess.waitUntilExited().exitCode }
            }
            var codes: [Int32] = []
            for await code in group { codes.append(code) }
            return codes
        }
        #expect(exitCodes.count == childCount)
        #expect(exitCodes.allSatisfy { $0 == 0 }, "All 15 children must exit cleanly with code 0, got \(exitCodes)")

        // Allow brief settle for async Swift task deallocations, then verify 0 leaked pipe/kqueue FDs.
        let finalFDs = countOpenFDs()
        #expect(
            finalFDs <= baselineFDs + 2,
            "Expected 0 leaked FDs across 15 StreamingProcessSessions (baseline=\(baselineFDs), final=\(finalFDs))"
        )

        // Also verify dedicated timerQueue timeout kills a hung child cleanly under DispatchSource with 0 FD leak.
        let timeoutStart = ContinuousClock.now
        let hung = try StreamingProcessSession.launch(
            configuration: StreamingProcessConfiguration(
                executable: URL(fileURLWithPath: "/bin/sleep"),
                arguments: ["30"],
                enableStdin: false,
                timeout: .milliseconds(250)
            )
        )
        let hungExit = await hung.waitUntilExited()
        #expect(hungExit.timedOut == true)
        #expect(hungExit.exitCode == -1)
        #expect(ContinuousClock.now - timeoutStart < .seconds(3))
        #expect(countOpenFDs() <= baselineFDs + 2)
    }
}
