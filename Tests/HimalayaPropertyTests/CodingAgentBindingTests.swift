import Darwin
import Foundation
import Testing
import HimalayaCore
@testable import HimalayaInfra
@testable import HimalayaFeatures

@Suite("Coding Agent Config Manager, llama-server Coding Flags & ViewModel Closed Loop", .serialized)
struct CodingAgentBindingTests {

    // MARK: - Isolated Temp Sandbox Helpers

    private func makeSandbox(
        _ label: String,
        installedCLIs: [CodingAgentKind] = CodingAgentKind.allCases
    ) throws -> (root: URL, home: URL, paths: AppSupportPaths, binDir: URL, manager: CodingAgentConfigManager) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("himalaya-agent-\(label)-\(UUID().uuidString)", isDirectory: true)
        let home = root.appendingPathComponent("home", isDirectory: true)
        let appSupport = root.appendingPathComponent("app-support", isDirectory: true)
        let binDir = root.appendingPathComponent("bin", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: binDir, withIntermediateDirectories: true)

        for cli in installedCLIs {
            let binURL = binDir.appendingPathComponent(cli.cliExecutableName, isDirectory: false)
            try AtomicFileStore.writeAtomically(Data("#!/bin/sh\nexit 0\n".utf8), to: binURL, permissions: 0o700)
        }

        let paths = AppSupportPaths(rootURL: appSupport)
        let manager = CodingAgentConfigManager(
            appSupportPaths: paths,
            homeDirectoryURL: home,
            cliSearchPaths: [binDir.path],
            logCenter: nil
        )
        return (root, home, paths, binDir, manager)
    }

    private func makeDescriptor(
        endpointID: String = "m-s-test-ep-1",
        port: Int = 8000,
        alias: String = "himalaya-qwen3-32b",
        displayName: String = "Qwen3-32B",
        contextWindow: Int = 65_536,
        maxTokens: Int = 8_192,
        reasoning: Bool = true
    ) -> CodingAgentEndpointDescriptor {
        CodingAgentEndpointDescriptor(
            endpointID: endpointID,
            baseURLRoot: "http://127.0.0.1:\(port)",
            openAIBaseURL: "http://127.0.0.1:\(port)/v1",
            modelAlias: alias,
            modelDisplayName: displayName,
            contextWindow: contextWindow,
            maxTokens: maxTokens,
            supportsReasoning: reasoning
        )
    }

    private func readJSONDict(at url: URL) throws -> [String: Any] {
        let data = try AtomicFileStore.readData(at: url)
        return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    // MARK: - 1. Model Alias, VRAM-Adaptive Context & llama-server Script Contracts

    @Test("Model alias sanitization, VRAM-adaptive context window (T4/L4/A100), and llama-server --jinja/--alias/-c/-ctk")
    func llamaServerCodingAgentFlagsAndAdaptiveContext() {
        #expect(CodingAgentEndpointDescriptor.makeModelAlias(modelID: "qwen3-32b", customModelRepoID: nil) == "himalaya-qwen3-32b")
        #expect(CodingAgentEndpointDescriptor.makeModelAlias(modelID: "qwen25-7b", customModelRepoID: "bartowski/Qwen2.5-0.5B-Instruct-GGUF") == "himalaya-qwen2-5-0-5b-instruct")
        #expect(CodingAgentEndpointDescriptor.makeModelAlias(modelID: "custom", customModelRepoID: "Qwen/Qwen3-0.6B-GGUF") == "himalaya-qwen3-0-6b")

        // VRAM thresholds: <20GB -> 16384, 20..<40GB -> 32768, >=40GB -> 65536
        #expect(CodingAgentEndpointDescriptor.recommendedContextWindow(measuredVRAMGB: 15.0, accelerator: .t4) == 16_384)
        #expect(CodingAgentEndpointDescriptor.recommendedContextWindow(measuredVRAMGB: 22.5, accelerator: .l4) == 32_768)
        #expect(CodingAgentEndpointDescriptor.recommendedContextWindow(measuredVRAMGB: 40.0, accelerator: .a100) == 65_536)
        #expect(CodingAgentEndpointDescriptor.recommendedContextWindow(measuredVRAMGB: 80.0, accelerator: .a100) == 65_536)
        #expect(CodingAgentEndpointDescriptor.recommendedContextWindow(measuredVRAMGB: nil, accelerator: .t4) == 16_384)
        #expect(CodingAgentEndpointDescriptor.recommendedContextWindow(measuredVRAMGB: nil, accelerator: .l4) == 32_768)
        #expect(CodingAgentEndpointDescriptor.recommendedContextWindow(measuredVRAMGB: nil, accelerator: .a100) == 65_536)

        // Verify ColabCLIRunner builds matching --alias, --jinja, VRAM-adaptive -c, and safe -ctk/-ctv probe
        var t4Draft = ComputeDraftConfig.defaultConfig(for: .llm)
        t4Draft.accelerator = .t4
        t4Draft.modelID = "qwen3-32b"
        let t4Script = ColabCLIRunner.buildRemoteWorkloadScript(
            prelude: "_himalaya_env = {}",
            config: t4Draft,
            measuredVRAMGB: 15.0
        )
        #expect(t4Script.contains(#"MODEL_ALIAS = "himalaya-qwen3-32b""#))
        #expect(t4Script.contains("CONTEXT_WINDOW = 16384"))
        #expect(t4Script.contains("\"--alias\", alias"))
        #expect(t4Script.contains("MODEL_ALIAS, CONTEXT_WINDOW"))
        #expect(t4Script.contains("\"--jinja\""))
        #expect(t4Script.contains("\"-c\", str(context_window)"))
        #expect(t4Script.contains("\"-fa\", \"on\""))
        #expect(t4Script.contains("return [\"f16\", \"q8_0\"]"))
        #expect(t4Script.contains("\"-ctk\", kv_type, \"-ctv\", kv_type"))
        #expect(t4Script.contains("def _warmup_llm_inference("))
        #expect(t4Script.contains("/v1/chat/completions"))
        #expect(t4Script.contains(#""max_tokens": 1"#))
        #expect(t4Script.contains(#"_emit("healthChecking", 0.95)"#))
        #expect(t4Script.contains("workload_warmup_timeout"))
        #expect(t4Script.contains("workload_warmup_failed"))

        var l4Draft = t4Draft
        l4Draft.accelerator = .l4
        let l4Script = ColabCLIRunner.buildRemoteWorkloadScript(
            prelude: "_himalaya_env = {}",
            config: l4Draft,
            measuredVRAMGB: 24.0
        )
        #expect(l4Script.contains("CONTEXT_WINDOW = 32768"))

        // Verify descriptor baseURLRoot strictly strips `/v1` while openAIBaseURL appends `/v1`
        let desc = CodingAgentEndpointDescriptor(
            endpointID: "ep-1",
            baseURLRoot: "http://127.0.0.1:8000/v1/",
            openAIBaseURL: "http://127.0.0.1:8000",
            modelAlias: "qwen3-32b",
            modelDisplayName: "Qwen3-32B",
            contextWindow: 16_384,
            maxTokens: 8_192,
            supportsReasoning: true
        )
        #expect(desc.baseURLRoot == "http://127.0.0.1:8000")
        #expect(desc.openAIBaseURL == "http://127.0.0.1:8000/v1")
        #expect(desc.modelAlias == "himalaya-qwen3-32b")
    }

    // MARK: - 2. Pi & OpenCode Zero-Loss Provider Import, Idempotency & Cleanup

    @Test("Pi and OpenCode preserve unrelated providers and top-level model across import, idempotent re-import, and cleanup")
    func piAndOpenCodeZeroLossImportAndCleanup() async throws {
        let sb = try makeSandbox("pi-opencode")
        defer { try? FileManager.default.removeItem(at: sb.root) }

        // Seed existing user Pi models.json with another provider
        let piSeed: [String: Any] = [
            "providers": [
                "existing-custom": [
                    "baseUrl": "https://example.invalid/v1",
                    "api": "openai-completions",
                    "apiKey": "user-key"
                ]
            ],
            "userMeta": "keep-me"
        ]
        try AtomicFileStore.writeAtomically(
            try JSONSerialization.data(withJSONObject: piSeed, options: [.prettyPrinted]),
            to: sb.manager.piModelsURL(),
            permissions: 0o600
        )

        // Seed existing user OpenCode opencode.json with a default top-level `model` and another provider
        let ocSeed: [String: Any] = [
            "model": "anthropic/claude-sonnet-4",
            "provider": [
                "my-provider": [
                    "name": "My Provider"
                ]
            ]
        ]
        try AtomicFileStore.writeAtomically(
            try JSONSerialization.data(withJSONObject: ocSeed, options: [.prettyPrinted]),
            to: sb.manager.opencodeConfigURL(),
            permissions: 0o600
        )

        let d1 = makeDescriptor(port: 8000, alias: "himalaya-qwen3-32b", contextWindow: 32_768)
        let first = await sb.manager.importBindings(agents: [.pi, .opencode], descriptor: d1)
        #expect(first[.pi]?.phase == .imported)
        #expect(first[.opencode]?.phase == .imported)

        // Idempotent repeat import with updated port & alias
        let d2 = makeDescriptor(port: 8001, alias: "himalaya-qwen25-7b", contextWindow: 16_384, reasoning: false)
        let second = await sb.manager.importBindings(agents: [.pi, .opencode], descriptor: d2)
        #expect(second[.pi]?.phase == .imported)
        #expect(second[.opencode]?.phase == .imported)

        // Verify Pi JSON contents
        let piRoot = try readJSONDict(at: sb.manager.piModelsURL())
        #expect(piRoot["userMeta"] as? String == "keep-me")
        let piProviders = try #require(piRoot["providers"] as? [String: Any])
        #expect(piProviders["existing-custom"] != nil)
        let piHimalaya = try #require(piProviders["himalaya-colab"] as? [String: Any])
        #expect(piHimalaya["baseUrl"] as? String == "http://127.0.0.1:8001/v1")
        #expect(piHimalaya["api"] as? String == "openai-completions")
        #expect(piHimalaya["apiKey"] as? String == "himalaya-local")
        let piModels = try #require(piHimalaya["models"] as? [[String: Any]])
        #expect(piModels.count == 1)
        #expect(piModels[0]["id"] as? String == "himalaya-qwen25-7b")
        #expect(piModels[0]["contextWindow"] as? Int == 16_384)

        // Verify OpenCode JSON contents & untouched top-level `model`
        let ocRoot = try readJSONDict(at: sb.manager.opencodeConfigURL())
        #expect(ocRoot["model"] as? String == "anthropic/claude-sonnet-4")
        let ocProviders = try #require(ocRoot["provider"] as? [String: Any])
        #expect(ocProviders["my-provider"] != nil)
        let ocHimalaya = try #require(ocProviders["himalaya-colab"] as? [String: Any])
        #expect(ocHimalaya["npm"] as? String == "@ai-sdk/openai-compatible")
        let ocOptions = try #require(ocHimalaya["options"] as? [String: Any])
        #expect(ocOptions["baseURL"] as? String == "http://127.0.0.1:8001/v1")
        let ocModels = try #require(ocHimalaya["models"] as? [String: Any])
        #expect(ocModels["himalaya-qwen25-7b"] != nil)

        // Cleanup removes ONLY himalaya-colab while keeping everything else intact
        let cleaned = await sb.manager.cleanupBindings(agents: [.pi, .opencode])
        #expect(cleaned[.pi]?.phase == .readyToImport)
        #expect(cleaned[.opencode]?.phase == .readyToImport)

        let piAfter = try readJSONDict(at: sb.manager.piModelsURL())
        let piProvidersAfter = try #require(piAfter["providers"] as? [String: Any])
        #expect(piProvidersAfter["himalaya-colab"] == nil)
        #expect(piProvidersAfter["existing-custom"] != nil)

        let ocAfter = try readJSONDict(at: sb.manager.opencodeConfigURL())
        #expect(ocAfter["model"] as? String == "anthropic/claude-sonnet-4")
        let ocProvidersAfter = try #require(ocAfter["provider"] as? [String: Any])
        #expect(ocProvidersAfter["himalaya-colab"] == nil)
        #expect(ocProvidersAfter["my-provider"] != nil)
    }

    // MARK: - 3. Codex CLI Fenced TOML Comment Preservation, Idempotency & Profile V2 Cleanup

    @Test("Codex preserves comments/indentation/default model, replaces fence idempotently, writes profile v2 file, and restores byte-for-byte on cleanup")
    func codexFencedTOMLIdempotencyAndRestoration() async throws {
        let sb = try makeSandbox("codex")
        defer { try? FileManager.default.removeItem(at: sb.root) }

        let originalTOML = """
        # User custom Codex config
        model = "o3"
        approval_policy = "on-request"

          # Indented comment to preserve verbatim
        [mcp_servers.example]
          command = "npx"
        """ + "\n"

        try AtomicFileStore.writeAtomically(Data(originalTOML.utf8), to: sb.manager.codexConfigURL(), permissions: 0o600)

        let d1 = makeDescriptor(port: 8000, alias: "himalaya-qwen3-32b")
        let first = await sb.manager.importBindings(agents: [.codex], descriptor: d1)
        #expect(first[.codex]?.phase == .imported)

        // Re-import with updated port & alias -> must replace fence IN-PLACE with ZERO duplicate blocks
        let d2 = makeDescriptor(port: 8010, alias: "himalaya-qwen3-0-6b")
        let second = await sb.manager.importBindings(agents: [.codex], descriptor: d2)
        #expect(second[.codex]?.phase == .imported)

        let configAfter = String(decoding: try AtomicFileStore.readData(at: sb.manager.codexConfigURL()), as: UTF8.self)
        #expect(configAfter.contains("# User custom Codex config"))
        #expect(configAfter.contains("  # Indented comment to preserve verbatim"))
        #expect(configAfter.contains(#"model = "o3""#))
        #expect(configAfter.contains("[model_providers.himalaya_colab]"))
        #expect(configAfter.contains(#"base_url = "http://127.0.0.1:8010/v1""#))
        #expect(configAfter.contains(#"wire_api = "responses""#))
        #expect(configAfter.contains("requires_openai_auth = false"))
        #expect(configAfter.contains("supports_websockets = false"))
        // Codex CLI 0.166+ forbids legacy [profiles.himalaya] inside config.toml
        #expect(!configAfter.contains("[profiles.himalaya]"))

        // Verify exactly 1 BEGIN and 1 END marker (strict idempotency)
        let beginCount = configAfter.components(separatedBy: CodingAgentConfigManager.managedFenceBegin).count - 1
        let endCount = configAfter.components(separatedBy: CodingAgentConfigManager.managedFenceEnd).count - 1
        #expect(beginCount == 1)
        #expect(endCount == 1)

        // Verify Codex profile v2 file (~/.codex/himalaya.config.toml)
        let profileAfter = String(decoding: try AtomicFileStore.readData(at: sb.manager.codexProfileURL()), as: UTF8.self)
        #expect(profileAfter.contains(#"model_provider = "himalaya_colab""#))
        #expect(profileAfter.contains(#"model = "himalaya-qwen3-0-6b""#))

        // Cleanup restores config.toml byte-for-byte and removes himalaya.config.toml
        let cleaned = await sb.manager.cleanupBindings(agents: [.codex])
        #expect(cleaned[.codex]?.phase == .readyToImport)

        let restoredConfig = String(decoding: try AtomicFileStore.readData(at: sb.manager.codexConfigURL()), as: UTF8.self)
        #expect(restoredConfig == originalTOML)
        #expect(!FileManager.default.fileExists(atPath: sb.manager.codexProfileURL().path))
    }

    // MARK: - 4. Claude Code: Absent-Delete, Present-Restore Across Double Import & User-Edit Conflict Guard

    @Test("Claude Code handles originally-absent cleanup (including empty env removal), double-import snapshot preservation, and user-edit conflict protection")
    func claudeCodeSnapshotAndFingerprintGuards() async throws {
        // Case A: Originally absent (no env key before) -> writes root URL WITHOUT /v1, cleanup deletes all 3 keys AND empty env
        do {
            let sb = try makeSandbox("claude-absent")
            defer { try? FileManager.default.removeItem(at: sb.root) }

            let initial: [String: Any] = ["theme": "dark"]
            try AtomicFileStore.writeAtomically(
                try JSONSerialization.data(withJSONObject: initial, options: [.prettyPrinted]),
                to: sb.manager.claudeSettingsURL(),
                permissions: 0o600
            )

            let d = makeDescriptor(port: 8000, alias: "himalaya-qwen3-32b")
            let res = await sb.manager.importBindings(agents: [.claudeCode], descriptor: d)
            #expect(res[.claudeCode]?.phase == .imported)

            // Verify ledger exists with 0o600 permissions
            var st = stat()
            #expect(lstat(sb.paths.computeAgentBindingsFileURL.path, &st) == 0)
            #expect((st.st_mode & 0o777) == 0o600)

            let settings = try readJSONDict(at: sb.manager.claudeSettingsURL())
            let env = try #require(settings["env"] as? [String: Any])
            #expect(env["ANTHROPIC_BASE_URL"] as? String == "http://127.0.0.1:8000")
            #expect(!(env["ANTHROPIC_BASE_URL"] as? String ?? "").contains("/v1"))
            #expect(env["ANTHROPIC_AUTH_TOKEN"] as? String == "himalaya-local")
            #expect(env["ANTHROPIC_MODEL"] as? String == "himalaya-qwen3-32b")

            let cleaned = await sb.manager.cleanupBindings(agents: [.claudeCode])
            #expect(cleaned[.claudeCode]?.phase == .readyToImport)

            let after = try readJSONDict(at: sb.manager.claudeSettingsURL())
            #expect(after["theme"] as? String == "dark")
            #expect(after["env"] == nil, "Empty env object created solely by Himalaya must be removed on cleanup")
        }

        // Case B: Originally present values + double re-import -> MUST NEVER clobber first snapshot, restores true original!
        do {
            let sb = try makeSandbox("claude-double-import")
            defer { try? FileManager.default.removeItem(at: sb.root) }

            let initial: [String: Any] = [
                "env": [
                    "ANTHROPIC_BASE_URL": "https://original.example.invalid",
                    "ANTHROPIC_AUTH_TOKEN": "orig-token-placeholder",
                    "ANTHROPIC_MODEL": "claude-sonnet-4",
                    "UNRELATED_FLAG": "keep"
                ]
            ]
            try AtomicFileStore.writeAtomically(
                try JSONSerialization.data(withJSONObject: initial, options: [.prettyPrinted]),
                to: sb.manager.claudeSettingsURL(),
                permissions: 0o600
            )

            // Import #1
            _ = await sb.manager.importBindings(
                agents: [.claudeCode],
                descriptor: makeDescriptor(port: 8000, alias: "himalaya-first")
            )
            // Import #2 (different port & alias — classic bug would overwrite original snapshot with port 8000!)
            let res2 = await sb.manager.importBindings(
                agents: [.claudeCode],
                descriptor: makeDescriptor(port: 8009, alias: "himalaya-second")
            )
            #expect(res2[.claudeCode]?.phase == .imported)

            // Cleanup must restore TRUE original values, NOT port 8000 / himalaya-first!
            let cleaned = await sb.manager.cleanupBindings(agents: [.claudeCode])
            #expect(cleaned[.claudeCode]?.phase == .readyToImport)

            let after = try readJSONDict(at: sb.manager.claudeSettingsURL())
            let envAfter = try #require(after["env"] as? [String: Any])
            #expect(envAfter["ANTHROPIC_BASE_URL"] as? String == "https://original.example.invalid")
            #expect(envAfter["ANTHROPIC_AUTH_TOKEN"] as? String == "orig-token-placeholder")
            #expect(envAfter["ANTHROPIC_MODEL"] as? String == "claude-sonnet-4")
            #expect(envAfter["UNRELATED_FLAG"] as? String == "keep")
        }

        // Case C: User manually modifies ANTHROPIC_BASE_URL while running -> cleanup preserves user's edit & marks .modifiedByUser
        do {
            let sb = try makeSandbox("claude-user-modified")
            defer { try? FileManager.default.removeItem(at: sb.root) }

            _ = await sb.manager.importBindings(
                agents: [.claudeCode],
                descriptor: makeDescriptor(port: 8000, alias: "himalaya-qwen3-32b")
            )

            // Simulate user manually changing ANTHROPIC_BASE_URL to their own endpoint
            var edited = try readJSONDict(at: sb.manager.claudeSettingsURL())
            var env = try #require(edited["env"] as? [String: Any])
            env["ANTHROPIC_BASE_URL"] = "https://user-manual-override.example.invalid"
            edited["env"] = env
            try AtomicFileStore.writeAtomically(
                try JSONSerialization.data(withJSONObject: edited, options: [.prettyPrinted]),
                to: sb.manager.claudeSettingsURL(),
                permissions: 0o600
            )

            let cleaned = await sb.manager.cleanupBindings(agents: [.claudeCode])
            #expect(cleaned[.claudeCode]?.phase == .modifiedByUser)

            let after = try readJSONDict(at: sb.manager.claudeSettingsURL())
            let envAfter = try #require(after["env"] as? [String: Any])
            #expect(envAfter["ANTHROPIC_BASE_URL"] as? String == "https://user-manual-override.example.invalid")
            // Unmodified Himalaya keys were still cleanly removed
            #expect(envAfter["ANTHROPIC_AUTH_TOKEN"] == nil)
            #expect(envAfter["ANTHROPIC_MODEL"] == nil)
        }
    }

    // MARK: - 5. Symlink Rejection & Malformed File Fail-Closed Guards

    @Test("All 4 agents reject symlinks and malformed JSON/TOML without clobbering outside targets")
    func symlinkRejectionAndMalformedFailClosed() async throws {
        let sb = try makeSandbox("security")
        defer { try? FileManager.default.removeItem(at: sb.root) }

        let outsideTarget = sb.root.appendingPathComponent("outside-secret.txt")
        let sentinel = "DO_NOT_TOUCH_SENTINEL"
        try AtomicFileStore.writeAtomically(Data(sentinel.utf8), to: outsideTarget, permissions: 0o600)

        // Create symlink at ~/.claude/settings.json -> outsideTarget
        let claudeDir = sb.manager.claudeSettingsURL().deletingLastPathComponent()
        try FileManager.default.createDirectory(at: claudeDir, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: sb.manager.claudeSettingsURL(), withDestinationURL: outsideTarget)

        // Create corrupted JSON at ~/.pi/agent/models.json
        try AtomicFileStore.writeAtomically(Data("{ broken json".utf8), to: sb.manager.piModelsURL(), permissions: 0o600)

        // Create non-object JSON root at ~/.config/opencode/opencode.json
        try AtomicFileStore.writeAtomically(Data("[1, 2, 3]".utf8), to: sb.manager.opencodeConfigURL(), permissions: 0o600)

        // Create corrupted half-fence at ~/.codex/config.toml
        let brokenFence = "model = \"o3\"\n# BEGIN HIMALAYA-COLAB MANAGED\n[broken]\n"
        try AtomicFileStore.writeAtomically(Data(brokenFence.utf8), to: sb.manager.codexConfigURL(), permissions: 0o600)

        let res = await sb.manager.importBindings(agents: Set(CodingAgentKind.allCases), descriptor: makeDescriptor())
        #expect(res[.claudeCode]?.phase == .failed)
        #expect(res[.pi]?.phase == .failed)
        #expect(res[.opencode]?.phase == .failed)
        #expect(res[.codex]?.phase == .failed)

        // Verify outside symlink target and corrupted user files were NOT overwritten
        #expect(String(decoding: try AtomicFileStore.readData(at: outsideTarget), as: UTF8.self) == sentinel)
        #expect(String(decoding: try AtomicFileStore.readData(at: sb.manager.piModelsURL()), as: UTF8.self) == "{ broken json")
        #expect(String(decoding: try AtomicFileStore.readData(at: sb.manager.opencodeConfigURL()), as: UTF8.self) == "[1, 2, 3]")
        #expect(String(decoding: try AtomicFileStore.readData(at: sb.manager.codexConfigURL()), as: UTF8.self) == brokenFence)
    }

    // MARK: - 6. ComputeViewModel Closed Loop: Auto-Import, Auto-Cleanup, SessionLost & Restart Stale Healing

    @Test("ComputeViewModel auto-imports on .ready, auto-cleans on wind-down with receipt count, and auto-heals stale bindings on restart or sessionLost")
    @MainActor
    func viewModelLifecycleClosedLoopAndStaleHealing() async throws {
        let sb = try makeSandbox("vm-loop")
        defer { try? FileManager.default.removeItem(at: sb.root) }

        let proxyHub = ProxyHubViewModel(
            paths: sb.paths,
            enableIO: false,
            overrideHealth: ProxyHealthReport(isHealthy: true, latencyMs: 10, socksReachable: true, httpReachable: true, httpsReachable: true),
            autoStartTasks: false
        )
        let backend = MockComputeBackendService(simulatedDelayMs: 1)

        // 1. Seed a stale leftover Claude Code binding from a prior crashed session
        let staleDesc = makeDescriptor(endpointID: "m-s-crashed-old", port: 8000, alias: "himalaya-old")
        _ = await sb.manager.importBindings(agents: [.claudeCode], descriptor: staleDesc)
        let staleCheck = await sb.manager.currentStatuses(activeEndpointID: nil)
        #expect(staleCheck[.claudeCode]?.phase == .staleNeedsCleanup)

        // 2. Boot ComputeViewModel with autoCleanupOnStop = true -> bootstrap auto-heals stale Claude Code config!
        let vm = ComputeViewModel(
            proxyHub: proxyHub,
            backend: backend,
            codingAgentManager: sb.manager,
            paths: sb.paths,
            logCenter: AppLogCenter(capacity: 32),
            enableIO: true,
            l10nProvider: { L10n(.zhHans) }
        )
        await vm.bootstrapIfNeeded()

        #expect(!vm.hasStaleCodingAgentBindings)
        #expect(vm.codingAgentStatuses[.claudeCode]?.phase == .readyToImport)
        #expect(!FileManager.default.fileExists(atPath: sb.manager.claudeSettingsURL().path),
                "Restart stale healing must remove originally-absent empty Claude Code settings.json")

        // 3. Start LLM run -> reaches .ready -> automatically imports all 4 installed coding agents!
        vm.setMountDrive(false)
        vm.requestStartRun()
        for _ in 0..<120 {
            if vm.pipelineMachine.isRunning && vm.importedCodingAgents.count == 4 { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(vm.pipelineMachine.isRunning)
        #expect(vm.importedCodingAgents.count == 4)
        #expect(FileManager.default.fileExists(atPath: sb.manager.codexProfileURL().path))

        // 4. Wind down stop -> automatically cleans all 4 agents & records lastStopCleanedAgentCount == 4
        vm.confirmWindDownStop(reason: .manualStop)
        for _ in 0..<120 {
            if case .receipt = vm.pipelineMachine.state { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(vm.lastStopCleanedAgentCount == 4)
        #expect(vm.importedCodingAgents.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: sb.manager.codexProfileURL().path))
        await vm.flushPersistenceForTesting()

        // 5. Verify backward-compatible ComputePersistedState decoding for legacy history.json without agentPreferences
        let legacyHistory: [String: Any] = [
            "draftConfig": try JSONSerialization.jsonObject(with: JSONEncoder().encode(ComputeDraftConfig.defaultConfig(for: .comfyui))),
            "guardsConfig": try JSONSerialization.jsonObject(with: JSONEncoder().encode(ComputeGuardsConfig(maxRunMinutes: 180))),
            "recentRuns": []
        ]
        try AtomicFileStore.writeAtomically(
            try JSONSerialization.data(withJSONObject: legacyHistory, options: [.prettyPrinted]),
            to: sb.paths.computeHistoryFileURL,
            permissions: 0o600
        )

        let vmLegacy = ComputeViewModel(
            proxyHub: proxyHub,
            backend: backend,
            codingAgentManager: sb.manager,
            paths: sb.paths,
            logCenter: AppLogCenter(capacity: 32),
            enableIO: true,
            l10nProvider: { L10n(.zhHans) }
        )
        await vmLegacy.bootstrapIfNeeded()
        #expect(vmLegacy.draftConfig.recipe == .comfyui)
        #expect(vmLegacy.guardsConfig.maxRunMinutes == 180)
        #expect(vmLegacy.agentPreferences.autoImportOnReady == true)
        #expect(vmLegacy.agentPreferences.autoCleanupOnStop == true)

        // 6. When autoCleanupOnStop == false, leftover stale binding surfaces hasStaleCodingAgentBindings == true
        vmLegacy.setCodingAgentAutoCleanup(false)
        await vmLegacy.flushPersistenceForTesting()
        _ = await sb.manager.importBindings(agents: [.claudeCode], descriptor: staleDesc)
        await vmLegacy.refreshCodingAgentStatusesAndReconcileStale(allowAutoCleanup: true)
        #expect(vmLegacy.hasStaleCodingAgentBindings)
        #expect(vmLegacy.staleCodingAgents == [.claudeCode])
    }

    @Test("Abnormal sessionLost automatically cleans up all 4 coding agents so zero dead local links remain")
    @MainActor
    func sessionLostAutoHealsAllCodingAgents() async throws {
        let sb = try makeSandbox("vm-session-lost")
        defer { try? FileManager.default.removeItem(at: sb.root) }

        let proxyHub = ProxyHubViewModel(
            paths: sb.paths,
            enableIO: false,
            overrideHealth: ProxyHealthReport(isHealthy: true, latencyMs: 10, socksReachable: true, httpReachable: true, httpsReachable: true),
            autoStartTasks: false
        )
        let backend = MockComputeBackendService(simulatedDelayMs: 1)
        let vm = ComputeViewModel(
            proxyHub: proxyHub,
            backend: backend,
            codingAgentManager: sb.manager,
            paths: sb.paths,
            logCenter: AppLogCenter(capacity: 32),
            enableIO: false,
            l10nProvider: { L10n(.zhHans) }
        )
        await vm.bootstrapIfNeeded()
        vm.setMountDrive(false)
        vm.requestStartRun()
        for _ in 0..<120 {
            if vm.pipelineMachine.isRunning && vm.importedCodingAgents.count == 4 { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(vm.importedCodingAgents.count == 4)
        #expect(FileManager.default.fileExists(atPath: sb.manager.codexProfileURL().path))

        await backend.setSSHTunnelErrorQueue([.sessionLost404])
        vm.simulateTunnelDropForActiveRun(manual: false)
        for _ in 0..<120 {
            if case .sessionLost = vm.pipelineMachine.state, vm.importedCodingAgents.isEmpty { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        if case .sessionLost = vm.pipelineMachine.state {
            // expected
        } else {
            Issue.record("Expected .sessionLost after remote HTTP 404 reclamation, got \(vm.pipelineMachine.state)")
        }
        #expect(vm.importedCodingAgents.isEmpty)
        #expect(!vm.hasStaleCodingAgentBindings)
        #expect(!FileManager.default.fileExists(atPath: sb.manager.codexProfileURL().path))
        #expect(!FileManager.default.fileExists(atPath: sb.manager.claudeSettingsURL().path))
    }

    @Test("When Local SSH fails and Cloudflare succeeds, Coding Agents seamlessly bind to the active Cloudflare HTTPS URL")
    @MainActor
    func cloudflareFallbackBindsCodingAgentsToCloudflareHTTPSURL() async throws {
        let sb = try makeSandbox("vm-cf-fallback-agents")
        defer { try? FileManager.default.removeItem(at: sb.root) }

        let proxyHub = ProxyHubViewModel(
            paths: sb.paths,
            enableIO: false,
            overrideHealth: ProxyHealthReport(isHealthy: true, latencyMs: 10, socksReachable: true, httpReachable: true, httpsReachable: true),
            autoStartTasks: false
        )
        let backend = MockComputeBackendService(simulatedDelayMs: 2)
        await backend.setShouldFailTunnelOpen(true)
        let vm = ComputeViewModel(
            proxyHub: proxyHub,
            backend: backend,
            codingAgentManager: sb.manager,
            paths: sb.paths,
            logCenter: AppLogCenter(capacity: 32),
            enableIO: false,
            l10nProvider: { L10n(.zhHans) }
        )
        await vm.bootstrapIfNeeded()
        vm.setMountDrive(false)
        vm.requestStartRun()

        for _ in 0..<200 {
            if vm.pipelineMachine.isRunning && vm.tunnelMachine.isCloudflareActive && vm.importedCodingAgents.count == 4 {
                break
            }
            try await Task.sleep(for: .milliseconds(15))
        }

        #expect(vm.pipelineMachine.isRunning)
        #expect(vm.tunnelMachine.isCloudflareActive)
        #expect(!vm.tunnelMachine.isSSHConnected)
        #expect(vm.importedCodingAgents.count == 4)

        let descriptor = try #require(vm.activeCodingAgentDescriptor)
        #expect(descriptor.baseURLRoot == "https://preview-tunnel.trycloudflare.com")
        #expect(descriptor.openAIBaseURL == "https://preview-tunnel.trycloudflare.com/v1")

        let claudeRoot = try readJSONDict(at: sb.manager.claudeSettingsURL())
        let claudeEnv = try #require(claudeRoot["env"] as? [String: Any])
        #expect(claudeEnv["ANTHROPIC_BASE_URL"] as? String == "https://preview-tunnel.trycloudflare.com")

        let codexConfig = String(decoding: try AtomicFileStore.readData(at: sb.manager.codexConfigURL()), as: UTF8.self)
        #expect(codexConfig.contains(#"base_url = "https://preview-tunnel.trycloudflare.com/v1""#))

        await vm.shutdownLocalSubprocessesOnAppTerminate()
    }

    // MARK: - 7. Audit Regression Tests (fnm/nvm Discovery, Claude Mid-Run User Edit + WAL Rollback, Codex Prepend, Termination Cleanup & External Takeover)

    @Test("defaultCLISearchPaths discovers CLIs in fnm/nvm/pnpm/mise under stripped Finder PATH with descending version priority")
    func defaultSearchPathsDiscoverFnmNvmPnpmMiseUnderStrippedPath() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("himalaya-agent-path-disc-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let fakeHome = root.appendingPathComponent("home", isDirectory: true)
        let appSupport = root.appendingPathComponent("app-support", isDirectory: true)

        let fnmV20Codex = fakeHome.appendingPathComponent(".local/share/fnm/node-versions/v20.11.0/installation/bin/codex")
        let fnmV22Codex = fakeHome.appendingPathComponent(".local/share/fnm/node-versions/v22.14.0/installation/bin/codex")
        let nvmPi = fakeHome.appendingPathComponent(".nvm/versions/node/v24.1.0/bin/pi")
        let pnpmOpenCode = fakeHome.appendingPathComponent("Library/pnpm/opencode")
        let miseClaude = fakeHome.appendingPathComponent(".local/share/mise/shims/claude")

        for url in [fnmV20Codex, fnmV22Codex, nvmPi, pnpmOpenCode, miseClaude] {
            try AtomicFileStore.writeAtomically(Data("#!/bin/sh\nexit 0\n".utf8), to: url, permissions: 0o700)
        }

        let searchPaths = CodingAgentConfigManager.defaultCLISearchPaths(
            homeDirectoryURL: fakeHome,
            environment: ["PATH": "/usr/bin:/bin"]
        )
        let manager = CodingAgentConfigManager(
            appSupportPaths: AppSupportPaths(rootURL: appSupport),
            homeDirectoryURL: fakeHome,
            cliSearchPaths: searchPaths,
            logCenter: nil
        )
        let detected = await manager.detectInstalledAgents()
        #expect(detected[.codex] == fnmV22Codex.path, "Newer fnm version v22 must take precedence over v20")
        #expect(detected[.pi] == nvmPi.path)
        #expect(detected[.opencode] == pnpmOpenCode.path)
        #expect(detected[.claudeCode] == miseClaude.path)
    }

    @Test("Claude Code re-import preserves mid-run user edits for cleanup, and WAL ledger rolls back cleanly on target write failure")
    func claudeMidRunUserEditPreservedAndWALRollbackOnFailure() async throws {
        // Part A: User edits ANTHROPIC_AUTH_TOKEN mid-run, then triggers re-import -> cleanup must restore user's mid-run token
        do {
            let sb = try makeSandbox("claude-midrun-edit")
            defer { try? FileManager.default.removeItem(at: sb.root) }

            _ = await sb.manager.importBindings(
                agents: [.claudeCode],
                descriptor: makeDescriptor(port: 8000, alias: "himalaya-first")
            )

            // User manually updates ANTHROPIC_AUTH_TOKEN while managed
            var settings = try readJSONDict(at: sb.manager.claudeSettingsURL())
            var env = try #require(settings["env"] as? [String: Any])
            env["ANTHROPIC_AUTH_TOKEN"] = "user-midrun-secret-99"
            settings["env"] = env
            try AtomicFileStore.writeAtomically(
                try JSONSerialization.data(withJSONObject: settings, options: [.prettyPrinted]),
                to: sb.manager.claudeSettingsURL(),
                permissions: 0o600
            )

            // Re-import updates Himalaya managed values
            let reimport = await sb.manager.importBindings(
                agents: [.claudeCode],
                descriptor: makeDescriptor(port: 8002, alias: "himalaya-second")
            )
            #expect(reimport[.claudeCode]?.phase == .imported)

            // Cleanup must restore user's mid-run edit ("user-midrun-secret-99") instead of wiping it to absent!
            let cleaned = await sb.manager.cleanupBindings(agents: [.claudeCode])
            #expect(cleaned[.claudeCode]?.phase == .readyToImport)

            let after = try readJSONDict(at: sb.manager.claudeSettingsURL())
            let envAfter = try #require(after["env"] as? [String: Any])
            #expect(envAfter["ANTHROPIC_AUTH_TOKEN"] as? String == "user-midrun-secret-99")
            #expect(envAfter["ANTHROPIC_BASE_URL"] == nil)
            #expect(envAfter["ANTHROPIC_MODEL"] == nil)
        }

        // Part B: WAL rollback on write failure leaves zero phantom ledger entries
        do {
            let sb = try makeSandbox("wal-rollback")
            defer { try? FileManager.default.removeItem(at: sb.root) }

            try AtomicFileStore.writeAtomically(Data("{ broken".utf8), to: sb.manager.piModelsURL(), permissions: 0o600)
            let res = await sb.manager.importBindings(agents: [.pi], descriptor: makeDescriptor())
            #expect(res[.pi]?.phase == .failed)

            let afterStatuses = await sb.manager.currentStatuses(activeEndpointID: nil)
            #expect(afterStatuses[.pi]?.phase == .readyToImport, "Failed import must roll back WAL ledger entry")
        }
    }

    @Test("Codex himalaya.config.toml prepends managed root keys before existing [table] sections and restores byte-for-byte")
    func codexProfilePrependsBeforeExistingTableSections() async throws {
        let sb = try makeSandbox("codex-profile-table")
        defer { try? FileManager.default.removeItem(at: sb.root) }

        let userProfileContent = """
        [sandbox_workspace_write]
        network_access = true
        """ + "\n"
        try AtomicFileStore.writeAtomically(
            Data(userProfileContent.utf8),
            to: sb.manager.codexProfileURL(),
            permissions: 0o600
        )

        let res = await sb.manager.importBindings(agents: [.codex], descriptor: makeDescriptor(port: 8000, alias: "himalaya-qwen3-32b"))
        #expect(res[.codex]?.phase == .imported)

        let imported = String(decoding: try AtomicFileStore.readData(at: sb.manager.codexProfileURL()), as: UTF8.self)
        let modelProviderRange = try #require(imported.range(of: #"model_provider = "himalaya_colab""#))
        let tableRange = try #require(imported.range(of: "[sandbox_workspace_write]"))
        #expect(modelProviderRange.lowerBound < tableRange.lowerBound, "Top-level keys must precede any [table] header")

        let cleaned = await sb.manager.cleanupBindings(agents: [.codex])
        #expect(cleaned[.codex]?.phase == .readyToImport)
        #expect(FileManager.default.fileExists(atPath: sb.manager.codexProfileURL().path))
        let restored = String(decoding: try AtomicFileStore.readData(at: sb.manager.codexProfileURL()), as: UTF8.self)
        #expect(restored == userProfileContent)
    }

    @Test("App termination cleans local coding agents without stopping remote VM, and external takeover never auto-imports")
    @MainActor
    func terminationCleansLocalAgentsAndExternalTakeoverSkipsAutoImport() async throws {
        // Case A: shutdownLocalSubprocessesOnAppTerminate cleans local bindings while leaving remote VM running
        do {
            let sb = try makeSandbox("vm-term-cleanup")
            defer { try? FileManager.default.removeItem(at: sb.root) }

            let proxyHub = ProxyHubViewModel(
                paths: sb.paths,
                enableIO: false,
                overrideHealth: ProxyHealthReport(isHealthy: true, latencyMs: 10, socksReachable: true, httpReachable: true, httpsReachable: true),
                autoStartTasks: false
            )
            let backend = MockComputeBackendService(simulatedDelayMs: 1)
            let vm = ComputeViewModel(
                proxyHub: proxyHub,
                backend: backend,
                codingAgentManager: sb.manager,
                paths: sb.paths,
                logCenter: AppLogCenter(capacity: 32),
                enableIO: false,
                l10nProvider: { L10n(.zhHans) }
            )
            await vm.bootstrapIfNeeded()
            vm.setMountDrive(false)
            vm.requestStartRun()
            for _ in 0..<120 {
                if vm.pipelineMachine.isRunning && vm.importedCodingAgents.count == 4 { break }
                try await Task.sleep(for: .milliseconds(15))
            }
            #expect(vm.importedCodingAgents.count == 4)

            await vm.shutdownLocalSubprocessesOnAppTerminate()
            #expect(vm.importedCodingAgents.isEmpty)
            #expect(!FileManager.default.fileExists(atPath: sb.manager.codexProfileURL().path))
            #expect(!FileManager.default.fileExists(atPath: sb.manager.claudeSettingsURL().path),
                    "App termination must clean up originally-absent Claude Code settings.json once tunnel closes")
            #expect((await backend.recordedStoppedEndpoints()).isEmpty, "App termination MUST NEVER stop remote VM")
        }

        // Case B: External takeover reaches .ready WITHOUT auto-importing; manual import still works
        do {
            let sb = try makeSandbox("vm-ext-takeover")
            defer { try? FileManager.default.removeItem(at: sb.root) }

            let extSession = ColabServerSession(
                endpoint: "m-s-ext-unknown-1",
                sessionName: nil,
                accelerator: .t4,
                hardwareLabel: "T4",
                isHighMem: false,
                origin: .externalBrowser,
                estimatedCUPerHour: 1.9,
                ageMinutes: 10,
                accountID: "preview-acct-1"
            )
            let proxyHub = ProxyHubViewModel(
                paths: sb.paths,
                enableIO: false,
                overrideHealth: ProxyHealthReport(isHealthy: true, latencyMs: 10, socksReachable: true, httpReachable: true, httpsReachable: true),
                autoStartTasks: false
            )
            let backend = MockComputeBackendService(sessions: [extSession], simulatedDelayMs: 1)
            let vm = ComputeViewModel(
                proxyHub: proxyHub,
                backend: backend,
                codingAgentManager: sb.manager,
                paths: sb.paths,
                logCenter: AppLogCenter(capacity: 32),
                enableIO: false,
                l10nProvider: { L10n(.zhHans) }
            )
            await vm.bootstrapIfNeeded()
            vm.requestTakeoverExternalSession(endpoint: extSession.endpoint)
            for _ in 0..<120 {
                if vm.pipelineMachine.isRunning { break }
                try await Task.sleep(for: .milliseconds(15))
            }
            #expect(vm.pipelineMachine.isRunning)
            try await Task.sleep(for: .milliseconds(80))
            #expect(vm.importedCodingAgents.isEmpty, "External takeover must NOT auto-import coding agent configs")

            // Manual import still works explicitly
            vm.importSelectedCodingAgents()
            for _ in 0..<120 {
                if vm.importedCodingAgents.count == 4 { break }
                try await Task.sleep(for: .milliseconds(15))
            }
            #expect(vm.importedCodingAgents.count == 4)
        }
    }

    // MARK: - 8. Hardening Regression Tests (Reentrancy/Cancellation, Corrupted Ledger, Empty Shell Removal, JSONC, TOML Conflicts, 0o400 & Dotfiles Symlinks)

    @Test("Concurrent importBindings x cleanupBindings serialize cleanly across await without torn Claude snapshots, and cancelled imports write zero dead ports")
    func concurrentReentrancySerializationAndCancellationSafety() async throws {
        let sb = try makeSandbox("concurrent-reentrancy")
        defer { try? FileManager.default.removeItem(at: sb.root) }

        // Seed real user Claude Code production credentials that MUST survive interleaved concurrent waves!
        let userClaudeSeed: [String: Any] = [
            "theme": "dark",
            "env": [
                "ANTHROPIC_BASE_URL": "https://api.anthropic.example.org",
                "ANTHROPIC_AUTH_TOKEN": "sk-ant-user-precious-prod-secret",
                "ANTHROPIC_MODEL": "claude-opus-4",
                "USER_EXTRA": "keep-intact"
            ]
        ]
        try AtomicFileStore.writeAtomically(
            try JSONSerialization.data(withJSONObject: userClaudeSeed, options: [.prettyPrinted]),
            to: sb.manager.claudeSettingsURL(),
            permissions: 0o600
        )

        // 1. Pre-cancelled Task calling importBindings MUST NOT write any agent config or ledger entry!
        let cancelledImportTask = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(5))
            }
            return await sb.manager.importBindings(
                agents: Set(CodingAgentKind.allCases),
                descriptor: makeDescriptor(endpointID: "m-s-cancelled", port: 8999, alias: "himalaya-cancelled")
            )
        }
        cancelledImportTask.cancel()
        _ = await cancelledImportTask.value

        let afterCancelled = try readJSONDict(at: sb.manager.claudeSettingsURL())
        let envAfterCancelled = try #require(afterCancelled["env"] as? [String: Any])
        #expect(envAfterCancelled["ANTHROPIC_AUTH_TOKEN"] as? String == "sk-ant-user-precious-prod-secret")
        #expect(!FileManager.default.fileExists(atPath: sb.manager.piModelsURL().path))

        // 2. Interleaved concurrent importBindings + cleanupBindings storm across 12 tasks
        await withTaskGroup(of: Void.self) { group in
            for idx in 0..<12 {
                if idx % 2 == 0 {
                    let port = 8100 + idx
                    let desc = makeDescriptor(endpointID: "m-s-wave-\(idx)", port: port, alias: "himalaya-wave-\(idx)")
                    group.addTask {
                        _ = await sb.manager.importBindings(agents: Set(CodingAgentKind.allCases), descriptor: desc)
                    }
                } else {
                    group.addTask {
                        _ = await sb.manager.cleanupBindings(agents: nil)
                    }
                }
            }
        }

        // 3. Final cleanup MUST deterministically restore the user's true original Anthropic config (NEVER 127.0.0.1 / himalaya-local!)
        let finalClean = await sb.manager.cleanupBindings(agents: nil)
        for agent in CodingAgentKind.allCases {
            #expect(finalClean[agent]?.phase == .readyToImport)
        }

        let restoredClaude = try readJSONDict(at: sb.manager.claudeSettingsURL())
        let restoredEnv = try #require(restoredClaude["env"] as? [String: Any])
        #expect(restoredEnv["ANTHROPIC_BASE_URL"] as? String == "https://api.anthropic.example.org")
        #expect(restoredEnv["ANTHROPIC_AUTH_TOKEN"] as? String == "sk-ant-user-precious-prod-secret")
        #expect(restoredEnv["ANTHROPIC_MODEL"] as? String == "claude-opus-4")
        #expect(restoredEnv["USER_EXTRA"] as? String == "keep-intact")
    }

    @Test("Corrupted agent-bindings.json fails closed with 0o600 backup, and untracked himalaya-local/127.0.0.1 residue is never adopted as original user config")
    func corruptedLedgerFailClosedBackupAndUntrackedResidueGuard() async throws {
        // Part A: Corrupted agent-bindings.json -> backed up to agent-bindings.corrupt.json (0o600) & fail-closed
        do {
            let sb = try makeSandbox("corrupted-ledger")
            defer { try? FileManager.default.removeItem(at: sb.root) }

            let initial: [String: Any] = [
                "env": ["ANTHROPIC_AUTH_TOKEN": "sk-ant-real-key"]
            ]
            try AtomicFileStore.writeAtomically(
                try JSONSerialization.data(withJSONObject: initial),
                to: sb.manager.claudeSettingsURL(),
                permissions: 0o600
            )
            _ = await sb.manager.importBindings(agents: [.claudeCode], descriptor: makeDescriptor(port: 8000))

            let brokenPayload = "{ corrupted_ledger_payload: true"
            try AtomicFileStore.writeAtomically(
                Data(brokenPayload.utf8),
                to: sb.paths.computeAgentBindingsFileURL,
                permissions: 0o600
            )

            // Simulate app restart with a fresh CodingAgentConfigManager reading the corrupted ledger
            let restartedManager = CodingAgentConfigManager(
                appSupportPaths: sb.paths,
                homeDirectoryURL: sb.home,
                cliSearchPaths: [sb.binDir.path],
                logCenter: nil
            )

            let statuses = await restartedManager.currentStatuses(activeEndpointID: nil)
            #expect(statuses[.claudeCode]?.phase == .failed)
            #expect(statuses[.claudeCode]?.detailMessage == "corrupted_ledger")

            let importAttempt = await restartedManager.importBindings(
                agents: [.claudeCode],
                descriptor: makeDescriptor(port: 8005)
            )
            #expect(importAttempt[.claudeCode]?.phase == .failed)
            #expect(importAttempt[.claudeCode]?.detailMessage == "corrupted_ledger")

            // Verify 0o600 backup of the corrupted ledger was written and corrupted ledger was NOT clobber-erased
            var backupStat = stat()
            #expect(lstat(restartedManager.corruptedLedgerBackupURL.path, &backupStat) == 0)
            #expect((backupStat.st_mode & 0o777) == 0o600)
            let backedUpText = String(decoding: try AtomicFileStore.readData(at: restartedManager.corruptedLedgerBackupURL), as: UTF8.self)
            #expect(backedUpText == brokenPayload)
        }

        // Part B: Ledger deleted externally while settings.json still has himalaya-local / 127.0.0.1 -> refused fail-closed!
        do {
            let sb = try makeSandbox("untracked-residue")
            defer { try? FileManager.default.removeItem(at: sb.root) }

            let leftoverManagedSettings: [String: Any] = [
                "env": [
                    "ANTHROPIC_BASE_URL": "http://127.0.0.1:8000",
                    "ANTHROPIC_AUTH_TOKEN": "himalaya-local",
                    "ANTHROPIC_MODEL": "himalaya-qwen3-32b"
                ]
            ]
            try AtomicFileStore.writeAtomically(
                try JSONSerialization.data(withJSONObject: leftoverManagedSettings),
                to: sb.manager.claudeSettingsURL(),
                permissions: 0o600
            )

            let attempt = await sb.manager.importBindings(
                agents: [.claudeCode],
                descriptor: makeDescriptor(port: 8011, alias: "himalaya-new")
            )
            #expect(attempt[.claudeCode]?.phase == .failed)
            #expect(attempt[.claudeCode]?.detailMessage == "untracked_managed_residue")
        }

        // Part C: Legitimate user local proxy (`http://127.0.0.1:4000` / `http://localhost:11434` + real user token & model)
        //         MUST NOT be misclassified as Himalaya residue — imports cleanly and restores verbatim on cleanup!
        do {
            let sb = try makeSandbox("legit-local-proxy")
            defer { try? FileManager.default.removeItem(at: sb.root) }

            let userLocalGateway: [String: Any] = [
                "env": [
                    "ANTHROPIC_BASE_URL": "http://127.0.0.1:4000",
                    "ANTHROPIC_AUTH_TOKEN": "sk-local-litellm",
                    "ANTHROPIC_MODEL": "claude-3-7-sonnet"
                ]
            ]
            try AtomicFileStore.writeAtomically(
                try JSONSerialization.data(withJSONObject: userLocalGateway),
                to: sb.manager.claudeSettingsURL(),
                permissions: 0o600
            )

            let imported = await sb.manager.importBindings(
                agents: [.claudeCode],
                descriptor: makeDescriptor(port: 8000, alias: "himalaya-qwen3-32b")
            )
            #expect(imported[.claudeCode]?.phase == .imported)

            let cleaned = await sb.manager.cleanupBindings(agents: [.claudeCode])
            #expect(cleaned[.claudeCode]?.phase == .readyToImport)

            let restored = try readJSONDict(at: sb.manager.claudeSettingsURL())
            let restoredEnv = try #require(restored["env"] as? [String: Any])
            #expect(restoredEnv["ANTHROPIC_BASE_URL"] as? String == "http://127.0.0.1:4000")
            #expect(restoredEnv["ANTHROPIC_AUTH_TOKEN"] as? String == "sk-local-litellm")
            #expect(restoredEnv["ANTHROPIC_MODEL"] as? String == "claude-3-7-sonnet")
        }
    }

    @Test("Importing into an empty home with zero pre-existing config files removes all 5 empty shell files on cleanup even after re-import")
    func emptyHomeImportReimportAndCleanupDeletesAllShellFiles() async throws {
        let sb = try makeSandbox("no-seed-clean")
        defer { try? FileManager.default.removeItem(at: sb.root) }

        let allConfigURLs = [
            sb.manager.piModelsURL(),
            sb.manager.opencodeConfigURL(),
            sb.manager.codexConfigURL(),
            sb.manager.codexProfileURL(),
            sb.manager.claudeSettingsURL()
        ]
        for url in allConfigURLs {
            #expect(!FileManager.default.fileExists(atPath: url.path))
        }

        // Import #1 creates all 5 config files
        let first = await sb.manager.importBindings(
            agents: Set(CodingAgentKind.allCases),
            descriptor: makeDescriptor(port: 8000, alias: "himalaya-first")
        )
        for agent in CodingAgentKind.allCases {
            #expect(first[agent]?.phase == .imported)
        }
        for url in allConfigURLs {
            #expect(FileManager.default.fileExists(atPath: url.path))
        }

        // Import #2 (re-import) MUST NOT overwrite `configFileExistedBefore == false` with `true`!
        let second = await sb.manager.importBindings(
            agents: Set(CodingAgentKind.allCases),
            descriptor: makeDescriptor(port: 8002, alias: "himalaya-second")
        )
        for agent in CodingAgentKind.allCases {
            #expect(second[agent]?.phase == .imported)
        }

        // Cleanup removes ALL 5 files completely — zero `{}` or 0-byte shell files left behind!
        let cleaned = await sb.manager.cleanupBindings(agents: nil)
        for agent in CodingAgentKind.allCases {
            #expect(cleaned[agent]?.phase == .readyToImport)
        }
        for url in allConfigURLs {
            #expect(!FileManager.default.fileExists(atPath: url.path), "Expected \(url.lastPathComponent) deleted on cleanup")
        }
    }

    @Test("OpenCode supports JSONC comments and trailing commas while preserving // inside URLs, and rejects unclosed block comments")
    func openCodeJSONCCommentsAndTrailingCommas() async throws {
        let sb = try makeSandbox("opencode-jsonc")
        defer { try? FileManager.default.removeItem(at: sb.root) }

        let jsoncConfig = """
        {
          // User's preferred default model
          "$schema": "https://opencode.ai/config.json",
          "model": "anthropic/claude-sonnet-4", /* inline block comment */
          "provider": {
            "custom-gw": {
              "name": "Gateway // Not /* A Comment */",
              "options": {
                "baseURL": "https://gateway.example.org/v1",
              },
            },
          },
        }
        """
        try AtomicFileStore.writeAtomically(
            Data(jsoncConfig.utf8),
            to: sb.manager.opencodeConfigURL(),
            permissions: 0o600
        )

        let imported = await sb.manager.importBindings(agents: [.opencode], descriptor: makeDescriptor(port: 8000))
        #expect(imported[.opencode]?.phase == .imported)

        let root = try readJSONDict(at: sb.manager.opencodeConfigURL())
        #expect(root["$schema"] as? String == "https://opencode.ai/config.json")
        #expect(root["model"] as? String == "anthropic/claude-sonnet-4")
        let providers = try #require(root["provider"] as? [String: Any])
        let customGW = try #require(providers["custom-gw"] as? [String: Any])
        #expect(customGW["name"] as? String == "Gateway // Not /* A Comment */")
        let customOpts = try #require(customGW["options"] as? [String: Any])
        #expect(customOpts["baseURL"] as? String == "https://gateway.example.org/v1")
        #expect(providers["himalaya-colab"] != nil)

        let cleaned = await sb.manager.cleanupBindings(agents: [.opencode])
        #expect(cleaned[.opencode]?.phase == .readyToImport)
        let afterClean = try readJSONDict(at: sb.manager.opencodeConfigURL())
        let providersAfter = try #require(afterClean["provider"] as? [String: Any])
        #expect(providersAfter["himalaya-colab"] == nil)
        #expect(providersAfter["custom-gw"] != nil)

        // Unclosed `/*` block comment MUST fail closed without clobbering file
        let brokenJSONC = "{\n  /* unclosed comment\n  \"model\": \"x\"\n}\n"
        try AtomicFileStore.writeAtomically(Data(brokenJSONC.utf8), to: sb.manager.opencodeConfigURL(), permissions: 0o600)
        let failed = await sb.manager.importBindings(agents: [.opencode], descriptor: makeDescriptor(port: 8000))
        #expect(failed[.opencode]?.phase == .failed)
        #expect(String(decoding: try AtomicFileStore.readData(at: sb.manager.opencodeConfigURL()), as: UTF8.self) == brokenJSONC)
    }

    @Test("Codex rejects conflicting unmanaged [model_providers.himalaya_colab] table and duplicate root profile keys fail-closed")
    func codexUnmanagedTableAndDuplicateKeyConflictGuard() async throws {
        // Case A: User manually wrote an unfenced `[model_providers.himalaya_colab]` in config.toml
        do {
            let sb = try makeSandbox("codex-conflict-provider")
            defer { try? FileManager.default.removeItem(at: sb.root) }

            let userConflictTOML = """
            model = "o3"

            [model_providers.himalaya_colab]
            name = "User Handcrafted Table"
            base_url = "http://127.0.0.1:9999/v1"
            """ + "\n"
            try AtomicFileStore.writeAtomically(Data(userConflictTOML.utf8), to: sb.manager.codexConfigURL(), permissions: 0o600)

            let res = await sb.manager.importBindings(agents: [.codex], descriptor: makeDescriptor(port: 8000))
            #expect(res[.codex]?.phase == .failed)
            #expect(res[.codex]?.detailMessage == "conflicting_unmanaged_toml")
            #expect(String(decoding: try AtomicFileStore.readData(at: sb.manager.codexConfigURL()), as: UTF8.self) == userConflictTOML)
        }

        // Case B: User manually wrote an unfenced root `model = ...` in himalaya.config.toml
        do {
            let sb = try makeSandbox("codex-conflict-profile")
            defer { try? FileManager.default.removeItem(at: sb.root) }

            let profileConflictTOML = """
            model = "user-pinned-o4-mini"
            [sandbox_workspace_write]
            network_access = true
            """ + "\n"
            try AtomicFileStore.writeAtomically(Data(profileConflictTOML.utf8), to: sb.manager.codexProfileURL(), permissions: 0o600)

            let res = await sb.manager.importBindings(agents: [.codex], descriptor: makeDescriptor(port: 8000))
            #expect(res[.codex]?.phase == .failed)
            #expect(res[.codex]?.detailMessage == "conflicting_unmanaged_toml")
            #expect(String(decoding: try AtomicFileStore.readData(at: sb.manager.codexProfileURL()), as: UTF8.self) == profileConflictTOML)
        }
    }

    @Test("0o400 read-only configs are respected fail-closed, user-UID dotfiles symlink directories work seamlessly, and Claude non-string env values survive cleanup")
    func readOnlyProtectionDotfilesSymlinkDirsAndClaudeNonStringEnv() async throws {
        // Part A: 0o400 read-only protection across all 4 agents (zero overwrite, zero permission escalation)
        do {
            let sb = try makeSandbox("readonly-0400")
            defer {
                for url in [sb.manager.piModelsURL(), sb.manager.opencodeConfigURL(), sb.manager.codexConfigURL(), sb.manager.claudeSettingsURL()] {
                    _ = chmod(url.path, 0o600)
                }
                try? FileManager.default.removeItem(at: sb.root)
            }

            let targets = [
                (sb.manager.piModelsURL(), "{}\n"),
                (sb.manager.opencodeConfigURL(), "{}\n"),
                (sb.manager.codexConfigURL(), "model = \"o3\"\n"),
                (sb.manager.claudeSettingsURL(), "{\"theme\":\"dark\"}\n")
            ]
            for (url, content) in targets {
                try AtomicFileStore.writeAtomically(Data(content.utf8), to: url, permissions: 0o600)
                #expect(chmod(url.path, 0o400) == 0)
            }

            let res = await sb.manager.importBindings(agents: Set(CodingAgentKind.allCases), descriptor: makeDescriptor(port: 8000))
            for agent in CodingAgentKind.allCases {
                #expect(res[agent]?.phase == .failed)
                #expect(res[agent]?.detailMessage == "readonly_protected")
            }
            for (url, content) in targets {
                var st = stat()
                #expect(lstat(url.path, &st) == 0)
                #expect((st.st_mode & 0o777) == 0o400, "Must never escalate 0o400 permissions to 0o600")
                #expect(String(decoding: try Data(contentsOf: url), as: UTF8.self) == content)
            }
        }

        // Part B: User-owned UID dotfiles symlinked directories (`~/.claude`, `~/.codex`, `~/.config/opencode`, `~/.pi`)
        //         AND Claude non-string `existingEnv[key]` (`null` and integer `42`) preservation
        do {
            let sb = try makeSandbox("dotfiles-dirs")
            defer { try? FileManager.default.removeItem(at: sb.root) }

            let dotfilesRoot = sb.root.appendingPathComponent("dotfiles", isDirectory: true)
            let dotPi = dotfilesRoot.appendingPathComponent("pi", isDirectory: true)
            let dotOpenCode = dotfilesRoot.appendingPathComponent("opencode", isDirectory: true)
            let dotCodex = dotfilesRoot.appendingPathComponent("codex", isDirectory: true)
            let dotClaude = dotfilesRoot.appendingPathComponent("claude", isDirectory: true)

            for dir in [dotPi, dotOpenCode, dotCodex, dotClaude, sb.home.appendingPathComponent(".config", isDirectory: true)] {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            }

            try FileManager.default.createSymbolicLink(at: sb.home.appendingPathComponent(".pi"), withDestinationURL: dotPi)
            try FileManager.default.createSymbolicLink(at: sb.home.appendingPathComponent(".config/opencode"), withDestinationURL: dotOpenCode)
            try FileManager.default.createSymbolicLink(at: sb.home.appendingPathComponent(".codex"), withDestinationURL: dotCodex)
            try FileManager.default.createSymbolicLink(at: sb.home.appendingPathComponent(".claude"), withDestinationURL: dotClaude)

            // Seed Claude settings inside symlinked dotfiles directory with non-string JSON values (`null` and `42`)
            let nonStringClaudeJSON = #"{"env":{"ANTHROPIC_MODEL":null,"ANTHROPIC_AUTH_TOKEN":42,"KEEP_ME":true}}"#
            try AtomicFileStore.writeAtomically(
                Data(nonStringClaudeJSON.utf8),
                to: dotClaude.appendingPathComponent("settings.json"),
                permissions: 0o600
            )

            let imported = await sb.manager.importBindings(
                agents: Set(CodingAgentKind.allCases),
                descriptor: makeDescriptor(port: 8000, alias: "himalaya-qwen3-32b")
            )
            for agent in CodingAgentKind.allCases {
                #expect(imported[agent]?.phase == .imported, "Expected dotfiles symlink directory import to succeed for \(agent)")
            }

            // Verify dotfiles directory symlinks remain symlinks
            for rel in [".pi", ".config/opencode", ".codex", ".claude"] {
                var st = stat()
                #expect(lstat(sb.home.appendingPathComponent(rel).path, &st) == 0)
                #expect((st.st_mode & S_IFMT) == S_IFLNK)
            }

            let cleaned = await sb.manager.cleanupBindings(agents: nil)
            for agent in CodingAgentKind.allCases {
                #expect(cleaned[agent]?.phase == .readyToImport)
            }

            // Verify non-string `null` and `42` were restored in Claude `env` instead of being deleted as `.absent`!
            let restoredClaude = try readJSONDict(at: dotClaude.appendingPathComponent("settings.json"))
            let restoredEnv = try #require(restoredClaude["env"] as? [String: Any])
            #expect(restoredEnv["ANTHROPIC_MODEL"] is NSNull)
            #expect(restoredEnv["ANTHROPIC_AUTH_TOKEN"] as? Int == 42)
            #expect(restoredEnv["ANTHROPIC_BASE_URL"] == nil)
            #expect(restoredEnv["KEEP_ME"] as? Bool == true)
        }
    }

    // MARK: - 12. Phase 2 HA Hardening: Idempotent Skip Write, TOCTOU Conflict Guard & JSONC `.himalaya.bak` Backup

    @Test("CodingAgentConfigManager skips unchanged writes idempotently, aborts on TOCTOU concurrent edit as .modifiedByUser, and atomically backs up JSONC to .himalaya.bak")
    func codingAgentIdempotentSkipTOCTOUAndJSONCBackup() async throws {
        // 1. Idempotent skip write: re-importing identical alias & baseURL leaves inode + mtime untouched across all 4 agents
        do {
            let sb = try makeSandbox("idempotent-skip")
            defer { try? FileManager.default.removeItem(at: sb.root) }

            let desc = makeDescriptor(endpointID: "m-s-idem-1", port: 8000, alias: "himalaya-qwen3-32b")
            let first = await sb.manager.importBindings(agents: Set(CodingAgentKind.allCases), descriptor: desc)
            for agent in CodingAgentKind.allCases {
                #expect(first[agent]?.phase == .imported)
            }

            let trackedURLs = [
                sb.manager.piModelsURL(),
                sb.manager.opencodeConfigURL(),
                sb.manager.codexConfigURL(),
                sb.manager.codexProfileURL(),
                sb.manager.claudeSettingsURL()
            ]
            var beforeStats: [URL: (ino: ino_t, sec: Int, nsec: Int)] = [:]
            for url in trackedURLs {
                var st = stat()
                #expect(lstat(url.path, &st) == 0)
                beforeStats[url] = (st.st_ino, st.st_mtimespec.tv_sec, st.st_mtimespec.tv_nsec)
            }

            try await Task.sleep(for: .milliseconds(30))
            // Second import with identical alias & baseURL (even with a new endpointID after reattach) MUST NOT rewrite config files!
            let secondDesc = makeDescriptor(endpointID: "m-s-idem-2", port: 8000, alias: "himalaya-qwen3-32b")
            let second = await sb.manager.importBindings(agents: Set(CodingAgentKind.allCases), descriptor: secondDesc)
            for agent in CodingAgentKind.allCases {
                #expect(second[agent]?.phase == .imported)
            }
            for url in trackedURLs {
                var st = stat()
                #expect(lstat(url.path, &st) == 0)
                let prev = try #require(beforeStats[url])
                #expect(st.st_ino == prev.ino, "Idempotent re-import must not atomically replace unchanged \(url.lastPathComponent)")
                #expect(st.st_mtimespec.tv_sec == prev.sec && st.st_mtimespec.tv_nsec == prev.nsec, "Idempotent re-import must not alter mtime of \(url.lastPathComponent)")
            }
        }

        // 2. TOCTOU protection: concurrent external edit between prepare & commit aborts write, preserves user content, and reports .modifiedByUser
        do {
            let sb = try makeSandbox("toctou-guard")
            defer { try? FileManager.default.removeItem(at: sb.root) }

            let piURL = sb.manager.piModelsURL()
            try AtomicFileStore.writeAtomically(Data(#"{"providers":{"user":{"baseUrl":"https://api.example"}}}"#.utf8), to: piURL, permissions: 0o600)

            let concurrentUserEdit = #"{"providers":{"user":{"baseUrl":"https://edited-mid-flight.example"}}}"# + "\n"
            await sb.manager.setBeforeCommitHookForTesting {
                try? AtomicFileStore.writeAtomically(Data(concurrentUserEdit.utf8), to: piURL, permissions: 0o600)
            }
            let res = await sb.manager.importBindings(agents: [.pi], descriptor: makeDescriptor(endpointID: "m-s-toctou", port: 8000, alias: "himalaya-qwen3-32b"))
            await sb.manager.setBeforeCommitHookForTesting(nil)

            #expect(res[.pi]?.phase == .modifiedByUser)
            #expect(res[.pi]?.detailMessage == "modified_by_user")
            let onDisk = String(decoding: try Data(contentsOf: piURL), as: UTF8.self)
            #expect(onDisk == concurrentUserEdit, "TOCTOU guard must preserve user's concurrent edit without overwriting")
        }

        // 3. JSONC `.himalaya.bak` atomic backup on first OpenCode rewrite, preserved across subsequent model swaps
        do {
            let sb = try makeSandbox("jsonc-bak")
            defer { try? FileManager.default.removeItem(at: sb.root) }

            let opencodeURL = sb.manager.opencodeConfigURL()
            let backupURL = opencodeURL.appendingPathExtension("himalaya.bak")
            let originalJSONC = """
            {
              // User's original OpenCode JSONC comment
              "provider": {
                "existing": {
                  "name": "Existing Provider",
                },
              },
            }
            """
            try AtomicFileStore.writeAtomically(Data(originalJSONC.utf8), to: opencodeURL, permissions: 0o600)

            let first = await sb.manager.importBindings(agents: [.opencode], descriptor: makeDescriptor(endpointID: "m-s-jsonc-1", port: 8000, alias: "himalaya-model-a"))
            #expect(first[.opencode]?.phase == .imported)
            #expect(FileManager.default.fileExists(atPath: backupURL.path), "First JSONC rewrite must create .himalaya.bak")
            let bakContent1 = String(decoding: try Data(contentsOf: backupURL), as: UTF8.self)
            #expect(bakContent1 == originalJSONC, ".himalaya.bak must preserve exact original JSONC bytes including comments")

            // Subsequent swap with new alias must NOT clobber original .himalaya.bak
            let second = await sb.manager.importBindings(agents: [.opencode], descriptor: makeDescriptor(endpointID: "m-s-jsonc-1", port: 8000, alias: "himalaya-model-b"))
            #expect(second[.opencode]?.phase == .imported)
            let bakContent2 = String(decoding: try Data(contentsOf: backupURL), as: UTF8.self)
            #expect(bakContent2 == originalJSONC, "Subsequent swaps must preserve original user .himalaya.bak untouched")
        }
    }

    @Test("Auto-compaction hardening: scaled maxTokens (up to 32K), Pi llama-server compat, Codex context/auto-compact/idle-timeout, and Claude sub-model tier env keys")
    func autoCompactionHardeningAcrossAllCodingAgents() async throws {
        // 1. Proportional maxTokens scaling (eliminates 8192 hard cap that truncates reasoning compaction summaries)
        #expect(CodingAgentEndpointDescriptor.recommendedMaxTokens(contextWindow: 16_384) == 4_096)
        #expect(CodingAgentEndpointDescriptor.recommendedMaxTokens(contextWindow: 32_768) == 8_192)
        #expect(CodingAgentEndpointDescriptor.recommendedMaxTokens(contextWindow: 65_536) == 16_384)
        #expect(CodingAgentEndpointDescriptor.recommendedMaxTokens(contextWindow: 131_072) == 32_768)
        #expect(CodingAgentEndpointDescriptor.recommendedMaxTokens(contextWindow: 1_048_576) == 32_768)

        // Codex auto-compact token limit keeps 20-25% safety headroom below hard n_ctx
        #expect(CodingAgentEndpointDescriptor.recommendedCodexAutoCompactTokenLimit(contextWindow: 32_768, maxTokens: 8_192) == 24_576)
        #expect(CodingAgentEndpointDescriptor.recommendedCodexAutoCompactTokenLimit(contextWindow: 65_536, maxTokens: 16_384) == 49_152)
        #expect(CodingAgentEndpointDescriptor.recommendedCodexAutoCompactTokenLimit(contextWindow: 1_048_576, maxTokens: 32_768) == 838_861)

        let sb = try makeSandbox("compaction-hardening")
        defer { try? FileManager.default.removeItem(at: sb.root) }

        // Seed pre-existing Claude Haiku override to verify lossless snapshot & restoration
        let initialClaude: [String: Any] = [
            "env": [
                "ANTHROPIC_DEFAULT_HAIKU_MODEL": "claude-haiku-4-5",
                "UNRELATED_USER_FLAG": "1"
            ]
        ]
        try AtomicFileStore.writeAtomically(
            try JSONSerialization.data(withJSONObject: initialClaude, options: [.prettyPrinted]),
            to: sb.manager.claudeSettingsURL(),
            permissions: 0o600
        )

        let desc = CodingAgentEndpointDescriptor(
            endpointID: "ep-compact",
            baseURLRoot: "http://127.0.0.1:8001",
            openAIBaseURL: "http://127.0.0.1:8001/v1",
            modelAlias: "himalaya-qwen4-35b-a3b",
            modelDisplayName: "Qwen4-35B-A3B",
            contextWindow: 262_144,
            maxTokens: CodingAgentEndpointDescriptor.recommendedMaxTokens(contextWindow: 262_144),
            supportsReasoning: true
        )
        #expect(desc.maxTokens == 32_768)

        let imported = await sb.manager.importBindings(agents: Set(CodingAgentKind.allCases), descriptor: desc)
        for agent in CodingAgentKind.allCases {
            #expect(imported[agent]?.phase == .imported)
        }

        // Pi: compat prevents llama-server 400 on reasoning_effort / developer role / store / max_completion_tokens
        let piRoot = try readJSONDict(at: sb.manager.piModelsURL())
        let piProviders = try #require(piRoot["providers"] as? [String: Any])
        let piHimalaya = try #require(piProviders["himalaya-colab"] as? [String: Any])
        let piModels = try #require(piHimalaya["models"] as? [[String: Any]])
        #expect(piModels[0]["maxTokens"] as? Int == 32_768)
        let piCompat = try #require(piModels[0]["compat"] as? [String: Any])
        #expect(piCompat["supportsStore"] as? Bool == false)
        #expect(piCompat["supportsDeveloperRole"] as? Bool == false)
        #expect(piCompat["supportsReasoningEffort"] as? Bool == false)
        #expect(piCompat["maxTokensField"] as? String == "max_tokens")

        // OpenCode: output limit reflects scaled maxTokens
        let ocRoot = try readJSONDict(at: sb.manager.opencodeConfigURL())
        let ocProviders = try #require(ocRoot["provider"] as? [String: Any])
        let ocHimalaya = try #require(ocProviders["himalaya-colab"] as? [String: Any])
        let ocModels = try #require(ocHimalaya["models"] as? [String: Any])
        let ocModel = try #require(ocModels["himalaya-qwen4-35b-a3b"] as? [String: Any])
        let ocLimit = try #require(ocModel["limit"] as? [String: Any])
        #expect(ocLimit["context"] as? Int == 262_144)
        #expect(ocLimit["output"] as? Int == 32_768)

        // Codex: stream_idle_timeout_ms + model_context_window + model_auto_compact_token_limit
        let codexConfig = String(decoding: try AtomicFileStore.readData(at: sb.manager.codexConfigURL()), as: UTF8.self)
        #expect(codexConfig.contains("stream_idle_timeout_ms = 300000"))
        let codexProfile = String(decoding: try AtomicFileStore.readData(at: sb.manager.codexProfileURL()), as: UTF8.self)
        #expect(codexProfile.contains("model_context_window = 262144"))
        let expectedAutoCompact = CodingAgentEndpointDescriptor.recommendedCodexAutoCompactTokenLimit(contextWindow: 262_144, maxTokens: 32_768)
        #expect(codexProfile.contains("model_auto_compact_token_limit = \(expectedAutoCompact)"))

        // Claude Code: all sub-model tier env keys mapped to alias, then cleanly restored on cleanup
        let claudeRoot = try readJSONDict(at: sb.manager.claudeSettingsURL())
        let claudeEnv = try #require(claudeRoot["env"] as? [String: Any])
        for key in ["ANTHROPIC_MODEL", "ANTHROPIC_SMALL_FAST_MODEL", "ANTHROPIC_DEFAULT_HAIKU_MODEL", "ANTHROPIC_DEFAULT_SONNET_MODEL", "ANTHROPIC_DEFAULT_OPUS_MODEL"] {
            #expect(claudeEnv[key] as? String == "himalaya-qwen4-35b-a3b", "Missing Claude env key \(key)")
        }

        let cleaned = await sb.manager.cleanupBindings(agents: Set(CodingAgentKind.allCases))
        for agent in CodingAgentKind.allCases {
            #expect(cleaned[agent]?.phase == .readyToImport)
        }
        let restoredClaude = try readJSONDict(at: sb.manager.claudeSettingsURL())
        let restoredEnv = try #require(restoredClaude["env"] as? [String: Any])
        #expect(restoredEnv["ANTHROPIC_DEFAULT_HAIKU_MODEL"] as? String == "claude-haiku-4-5")
        #expect(restoredEnv["UNRELATED_USER_FLAG"] as? String == "1")
        #expect(restoredEnv["ANTHROPIC_SMALL_FAST_MODEL"] == nil)
        #expect(restoredEnv["ANTHROPIC_DEFAULT_SONNET_MODEL"] == nil)
        #expect(restoredEnv["ANTHROPIC_DEFAULT_OPUS_MODEL"] == nil)
    }
}
