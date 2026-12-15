import CryptoKit
import Darwin
import Foundation
import HimalayaCore
@testable import HimalayaFeatures
import HimalayaInfra
import os
import Testing

@Suite("Colab MCP Server, Stdio Bridge & Lark Webhook Notifications")
struct ColabMCPAndLarkWebhookTests {

    // MARK: - Helpers

    private func makeShortTempDir(prefix: String) throws -> URL {
        let dir = URL(fileURLWithPath: "/tmp", isDirectory: true)
            .appendingPathComponent("\(prefix)-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return dir
    }

    @MainActor
    private func makeTestComputeVM(
        backend: MockComputeBackendService = MockComputeBackendService(),
        notifier: ComputeLarkWebhookNotifier? = nil,
        tempDir: URL
    ) -> ComputeViewModel {
        let paths = AppSupportPaths(rootURL: tempDir)
        let proxyHub = ProxyHubViewModel(paths: paths, enableIO: false)
        return ComputeViewModel(
            proxyHub: proxyHub,
            backend: backend,
            paths: paths,
            logCenter: .shared,
            enableIO: false,
            larkWebhookNotifier: notifier
        )
    }

    private func decodeJSON(_ data: Data) throws -> MCPJSONValue {
        try JSONDecoder().decode(MCPJSONValue.self, from: data)
    }

    // MARK: - 1. MCP Protocol Core & Router Contracts

    @Test("MCPServerRouter negotiates versions, silences notifications, and enforces JSON-RPC 2.0 errors")
    func testMCPRouterCoreProtocol() async throws {
        let tempDir = try makeShortTempDir(prefix: "hmcp-core")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let vm = await makeTestComputeVM(tempDir: tempDir)
        let provider = ComputeMCPToolProvider(viewModel: vm)
        let router = MCPServerRouter(serverName: "Himalaya", serverVersion: "0.18.2", providers: [provider])

        // 1) initialize with supported version
        let initReq = Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26","capabilities":{},"clientInfo":{"name":"test","version":"1.0"}}}"#.utf8)
        let initRespData = try #require(await router.handleMessageData(initReq))
        let initJSON = try decodeJSON(initRespData)
        #expect(initJSON["id"] == .int(1))
        #expect(initJSON["result"]?["protocolVersion"] == .string("2025-03-26"))
        #expect(initJSON["result"]?["serverInfo"]?["name"] == .string("Himalaya"))

        // 2) notifications/initialized MUST return nil (no response for JSON-RPC notification)
        let notifReq = Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8)
        let notifResp = await router.handleMessageData(notifReq)
        #expect(notifResp == nil)

        // 3) ping succeeds
        let pingData = try #require(await router.handleMessageData(Data(#"{"jsonrpc":"2.0","id":"p1","method":"ping"}"#.utf8)))
        let pingJSON = try decodeJSON(pingData)
        #expect(pingJSON["id"] == .string("p1"))
        #expect(pingJSON["error"] == nil)

        // 4) tools/list returns all 22 Colab tools with valid schemas and annotations
        let listData = try #require(await router.handleMessageData(Data(#"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#.utf8)))
        let listJSON = try decodeJSON(listData)
        let tools = try #require(listJSON["result"]?["tools"]?.arrayValue)
        #expect(tools.count == ComputeMCPToolProvider.toolDefinitions.count)
        #expect(tools.count >= 22)
        let toolNames = Set(tools.compactMap { $0["name"]?.stringValue })
        #expect(toolNames.contains("colab_get_status"))
        #expect(toolNames.contains("colab_sniper_control"))
        #expect(toolNames.contains("colab_stop_run"))
        #expect(toolNames.contains("colab_lark_webhook"))
        let stopTool = try #require(tools.first { $0["name"] == .string("colab_stop_run") })
        #expect(stopTool["annotations"]?["destructiveHint"] == .bool(true))

        // 5) Parse error, unknown method, unknown tool
        let badJSON = try #require(await router.handleMessageData(Data("{broken".utf8)))
        #expect(try decodeJSON(badJSON)["error"]?["code"] == .int(Int64(MCPJSONRPCError.parseError)))

        let badMethod = try #require(await router.handleMessageData(Data(#"{"jsonrpc":"2.0","id":3,"method":"does/notExist"}"#.utf8)))
        #expect(try decodeJSON(badMethod)["error"]?["code"] == .int(Int64(MCPJSONRPCError.methodNotFound)))

        let badTool = try #require(await router.handleMessageData(Data(#"{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"nonexistent_tool","arguments":{}}}"#.utf8)))
        #expect(try decodeJSON(badTool)["error"]?["code"] == .int(Int64(MCPJSONRPCError.invalidParams)))
    }

    // MARK: - 2. Unix Socket Server + Stdio Bridge Real IPC Round-Trip

    @Test("MCPUnixSocketServer enforces 0600 permissions and round-trips through MCPStdioBridge over pipes")
    func testUnixSocketAndStdioBridgeRoundTrip() async throws {
        let tempDir = try makeShortTempDir(prefix: "hmcp-ipc")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let socketURL = tempDir.appendingPathComponent("mcp.sock", isDirectory: false)
        let vm = await makeTestComputeVM(tempDir: tempDir)
        let router = MCPServerRouter(serverName: "Himalaya", serverVersion: "0.18.2", providers: [ComputeMCPToolProvider(viewModel: vm)])
        let server = MCPUnixSocketServer(socketURL: socketURL, router: router)

        try server.start()
        defer { server.stop() }
        #expect(server.isRunning)

        // Verify socket file permissions are strictly 0600.
        var st = stat()
        #expect(lstat(socketURL.path, &st) == 0)
        #expect((st.st_mode & S_IFMT) == S_IFSOCK)
        #expect((st.st_mode & 0o777) == 0o600)

        // Wire real POSIX pipes into MCPStdioBridge.run
        var inPipe: [Int32] = [-1, -1]
        var outPipe: [Int32] = [-1, -1]
        var errPipe: [Int32] = [-1, -1]
        #expect(Darwin.pipe(&inPipe) == 0)
        #expect(Darwin.pipe(&outPipe) == 0)
        #expect(Darwin.pipe(&errPipe) == 0)

        let requests = [
            #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26"}}"#,
            #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#,
            #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"colab_get_status","arguments":{}}}"#
        ].joined(separator: "\n") + "\n"

        let bridgeTask = Task.detached(priority: .userInitiated) {
            let code = MCPStdioBridge.run(
                socketURL: socketURL,
                inputFD: inPipe[0],
                outputFD: outPipe[1],
                errorFD: errPipe[1]
            )
            _ = Darwin.close(inPipe[0])
            _ = Darwin.close(outPipe[1])
            _ = Darwin.close(errPipe[1])
            return code
        }

        let reqBytes = Data(requests.utf8)
        reqBytes.withUnsafeBytes { raw in
            if let base = raw.baseAddress {
                _ = Darwin.write(inPipe[1], base, raw.count)
            }
        }
        _ = Darwin.close(inPipe[1])

        // Read all stdout responses from the bridge
        var stdoutData = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = Darwin.read(outPipe[0], &buf, buf.count)
            if n <= 0 { break }
            stdoutData.append(contentsOf: buf[0..<n])
        }
        _ = Darwin.close(outPipe[0])
        _ = Darwin.close(errPipe[0])

        let exitCode = await bridgeTask.value
        #expect(exitCode == 0)

        let lines = String(decoding: stdoutData, as: UTF8.self)
            .split(separator: "\n", omittingEmptySubsequences: true)
            .map(String.init)
        #expect(lines.count == 2, "Expected exactly 2 JSON-RPC responses (notification must produce none), got \(lines.count)")

        let resp1 = try decodeJSON(Data(lines[0].utf8))
        #expect(resp1["id"] == .int(1))
        #expect(resp1["result"]?["serverInfo"]?["name"] == .string("Himalaya"))

        let resp2 = try decodeJSON(Data(lines[1].utf8))
        #expect(resp2["id"] == .int(2))
        let contentText = try #require(resp2["result"]?["content"]?.arrayValue?.first?["text"]?.stringValue)
        let statusPayload = try decodeJSON(Data(contentText.utf8))
        #expect(statusPayload["slot_count"] == .int(1))
        #expect(statusPayload["lark_webhook"]?["enabled"] == .bool(false))

        // Stopping server cleans up socket file.
        server.stop()
        #expect(!FileManager.default.fileExists(atPath: socketURL.path))
    }

    @Test("MCPStdioBridge returns -32002 serverUnavailable when Himalaya.app MCP socket is absent")
    func testStdioBridgeUnavailableError() async throws {
        let tempDir = try makeShortTempDir(prefix: "hmcp-down")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let absentSocket = tempDir.appendingPathComponent("missing.sock", isDirectory: false)

        var inPipe: [Int32] = [-1, -1]
        var outPipe: [Int32] = [-1, -1]
        var errPipe: [Int32] = [-1, -1]
        #expect(Darwin.pipe(&inPipe) == 0)
        #expect(Darwin.pipe(&outPipe) == 0)
        #expect(Darwin.pipe(&errPipe) == 0)

        let bridgeTask = Task.detached {
            let code = MCPStdioBridge.run(socketURL: absentSocket, inputFD: inPipe[0], outputFD: outPipe[1], errorFD: errPipe[1])
            _ = Darwin.close(inPipe[0]); _ = Darwin.close(outPipe[1]); _ = Darwin.close(errPipe[1])
            return code
        }

        let req = Data("{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"tools/list\"}\n".utf8)
        req.withUnsafeBytes { raw in
            if let base = raw.baseAddress { _ = Darwin.write(inPipe[1], base, raw.count) }
        }
        _ = Darwin.close(inPipe[1])

        var outData = Data()
        var buf = [UInt8](repeating: 0, count: 1024)
        while true {
            let n = Darwin.read(outPipe[0], &buf, buf.count)
            if n <= 0 { break }
            outData.append(contentsOf: buf[0..<n])
        }
        _ = Darwin.close(outPipe[0]); _ = Darwin.close(errPipe[0])

        let code = await bridgeTask.value
        #expect(code == 0)
        let resp = try decodeJSON(outData)
        #expect(resp["id"] == .int(9))
        #expect(resp["error"]?["code"] == .int(Int64(MCPJSONRPCError.serverUnavailable)))
    }

    // MARK: - 3. Colab MCP Adapter Operations & Safety Guards

    @Test("ComputeMCPToolProvider executes slot, config, sniper, webhook, and fail-closed stop guards")
    func testColabMCPToolOperations() async throws {
        let tempDir = try makeShortTempDir(prefix: "hmcp-ops")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let vm = await makeTestComputeVM(tempDir: tempDir)
        let provider = ComputeMCPToolProvider(viewModel: vm)

        // 1) Create a second slot via MCP
        let createRes = try #require(await provider.callTool(name: "colab_manage_slot", arguments: [
            "action": .string("create"),
            "recipe": .string("comfyui"),
            "accelerator": .string("l4")
        ]))
        #expect(!createRes.isError)
        let createJSON = try decodeJSON(Data(createRes.content[0].text.utf8))
        let newSlotID = try #require(createJSON["slot"]?["slot_id"]?.stringValue)
        #expect(createJSON["slot"]?["recipe"] == .string("comfyui"))
        #expect(createJSON["slot"]?["accelerator"] == .string("L4"))

        // 2) Configure slot via MCP
        let cfgRes = try #require(await provider.callTool(name: "colab_configure_slot", arguments: [
            "slot_id": .string(newSlotID),
            "accelerator": .string("a100"),
            "require_80gb": .bool(true),
            "idle_shutdown_minutes": .int(45),
            "cloudflare_enabled": .bool(true),
            "max_run_minutes": .int(240),
            "balance_floor_cu": .double(15.0)
        ]))
        #expect(!cfgRes.isError)
        let cfgJSON = try decodeJSON(Data(cfgRes.content[0].text.utf8))
        #expect(cfgJSON["slot"]?["accelerator"] == .string("A100"))
        #expect(cfgJSON["slot"]?["require_80gb"] == .bool(true))
        #expect(cfgJSON["slot"]?["idle_shutdown_minutes"] == .int(45))
        #expect(cfgJSON["slot"]?["cloudflare_enabled"] == .bool(true))

        // 3) Configure sniper via MCP
        let sniperCfg = try #require(await provider.callTool(name: "colab_sniper_configure", arguments: [
            "cadence": .string("steady"),
            "window_start_minute": .int(120),
            "window_end_minute": .int(300),
            "recurrence": .string("daily"),
            "immediate_auto_retry": .bool(true)
        ]))
        #expect(!sniperCfg.isError)
        let sniperJSON = try decodeJSON(Data(sniperCfg.content[0].text.utf8))
        #expect(sniperJSON["cadence"] == .string("steady"))
        #expect(sniperJSON["recurrence"] == .string("daily"))
        #expect(sniperJSON["immediate_auto_retry"] == .bool(true))

        // 4) Fail-closed destructive stop without confirm=true
        let refusedStop = try #require(await provider.callTool(name: "colab_stop_run", arguments: [
            "slot_id": .string(newSlotID),
            "confirm": .bool(false)
        ]))
        #expect(refusedStop.isError)
        #expect(refusedStop.content[0].text.contains("confirm: true"))

        // 5) Account removal is intentionally blocked via MCP
        let removeAcct = try #require(await provider.callTool(name: "colab_manage_accounts", arguments: [
            "action": .string("remove")
        ]))
        #expect(removeAcct.isError)

        // 6) Lark webhook configure via MCP never leaks URL/secret
        let whCfg = try #require(await provider.callTool(name: "colab_lark_webhook", arguments: [
            "action": .string("configure"),
            "enabled": .bool(true),
            "notify_on_sniper_acquire": .bool(true),
            "notify_on_manual_acquire": .bool(true),
            "notify_on_runtime_ready": .bool(false),
            "proxy_route": .string("followAppProxy")
        ]))
        #expect(!whCfg.isError)
        let whJSON = try decodeJSON(Data(whCfg.content[0].text.utf8))
        #expect(whJSON["enabled"] == .bool(true))
        #expect(whJSON["notify_on_manual_acquire"] == .bool(true))
        #expect(whJSON["notify_on_runtime_ready"] == .bool(false))
        #expect(whJSON["proxy_route"] == .string("followAppProxy"))

        // 7) Close idle second slot cleanly
        let closeRes = try #require(await provider.callTool(name: "colab_manage_slot", arguments: [
            "action": .string("close"),
            "slot_id": .string(newSlotID)
        ]))
        #expect(!closeRes.isError)
    }

    // MARK: - 4. Lark Webhook URL Validator, HMAC-SHA256 Signer & Delivery Contracts

    @Test("ColabLarkWebhookURLValidator strictly enforces Feishu/Lark official HTTPS allowlist")
    func testLarkWebhookURLValidator() {
        // Valid Feishu & Lark endpoints
        let validFeishu = "https://open.feishu.cn/open-apis/bot/v2/hook/11111111-2222-3333-4444-555555555555"
        let validLark = "https://open.larksuite.com/open-apis/bot/v2/hook/abcdef01-2345-6789-abcd-ef0123456789"
        #expect((try? ColabLarkWebhookURLValidator.validate(validFeishu).get()) != nil)
        #expect((try? ColabLarkWebhookURLValidator.validate(validLark).get()) != nil)

        // Reject insecure / SSRF / malformed URLs fail-closed
        let invalidURLs = [
            "",
            "http://open.feishu.cn/open-apis/bot/v2/hook/11111111-2222-3333-4444-555555555555",
            "https://evil.example.com/open-apis/bot/v2/hook/11111111-2222-3333-4444-555555555555",
            "https://127.0.0.1/open-apis/bot/v2/hook/11111111-2222-3333-4444-555555555555",
            "https://open.feishu.cn:8443/open-apis/bot/v2/hook/11111111-2222-3333-4444-555555555555",
            "https://open.feishu.cn/open-apis/bot/v2/hook/short",
            "https://open.feishu.cn/open-apis/bot/v2/hook/11111111-2222/extra",
            "https://open.feishu.cn/open-apis/bot/v2/hook/11111111-2222-3333?foo=bar",
            "https://open.feishu.cn/other/path/11111111-2222-3333"
        ]
        for raw in invalidURLs {
            let result = ColabLarkWebhookURLValidator.validate(raw)
            if case .success = result {
                Issue.record("Expected invalid Lark webhook URL to be rejected: \(raw)")
            }
        }
    }

    @Test("ColabLarkWebhookPayloadBuilder produces exact Feishu/Lark HMAC-SHA256 signature and detects API errors")
    func testLarkWebhookSigningAndResponseParsing() throws {
        let ts: Int64 = 1_700_000_000
        let secret = "test-lark-signing-secret"
        let sig = ColabLarkWebhookPayloadBuilder.computeSignature(timestampSeconds: ts, secret: secret)

        // Independent CryptoKit reference verification: key = "\(ts)\n\(secret)", message = empty Data
        let expectedKey = SymmetricKey(data: Data("\(ts)\n\(secret)".utf8))
        let expectedMAC = HMAC<SHA256>.authenticationCode(for: Data(), using: expectedKey)
        let expectedBase64 = Data(expectedMAC).base64EncodedString()
        #expect(sig == expectedBase64)

        let event = ColabLarkWebhookEvent(
            kind: .gpuAcquired,
            runID: 42,
            slotAlias: "LLM",
            accountEmail: "dev@example.com",
            accelerator: .a100,
            measuredVRAMGB: 80,
            runtimeRegion: "us-west1",
            recipe: .llm,
            modelDisplayName: "Qwen3-32B",
            wasAcquiredBySniper: true,
            timestamp: Date(timeIntervalSince1970: TimeInterval(ts))
        )
        let signedBody = try ColabLarkWebhookPayloadBuilder.buildRequestBody(event: event, secret: secret, timestampSeconds: ts)
        let signedJSON = try decodeJSON(signedBody)
        #expect(signedJSON["msg_type"] == .string("interactive"))
        #expect(signedJSON["timestamp"] == .string("\(ts)"))
        #expect(signedJSON["sign"] == .string(expectedBase64))

        // Unsigned request omits timestamp and sign
        let unsignedBody = try ColabLarkWebhookPayloadBuilder.buildRequestBody(event: event, secret: nil, timestampSeconds: ts)
        let unsignedJSON = try decodeJSON(unsignedBody)
        #expect(unsignedJSON["timestamp"] == nil)
        #expect(unsignedJSON["sign"] == nil)

        // Response parser: anti-false-green on HTTP 200 with code != 0
        #expect((try? ColabLarkWebhookPayloadBuilder.parseResponse(statusCode: 200, data: Data(#"{"code":0,"msg":"success"}"#.utf8)).get()) != nil)
        #expect((try? ColabLarkWebhookPayloadBuilder.parseResponse(statusCode: 200, data: Data(#"{"StatusCode":0,"StatusMessage":"success"}"#.utf8)).get()) != nil)

        let rejected = ColabLarkWebhookPayloadBuilder.parseResponse(statusCode: 200, data: Data(#"{"code":19021,"msg":"sign match fail"}"#.utf8))
        guard case .failure(.larkAPIRejected(let code, _)) = rejected else {
            Issue.record("Expected larkAPIRejected for code=19021")
            return
        }
        #expect(code == 19021)
    }

    @Test("ComputeLarkWebhookNotifier retries transient 5xx/429, deduplicates by (runID, kind), and stops on 19021")
    func testLarkWebhookNotifierRetryAndDedup() async throws {
        let validURL = "https://open.feishu.cn/open-apis/bot/v2/hook/11111111-2222-3333-4444-555555555555"
        let attemptsBox = OSAllocatedUnfairLock(initialState: 0)

        let notifier = ComputeLarkWebhookNotifier(
            secretProvider: { key in
                switch key {
                case .larkWebhookURL: return validURL
                case .larkWebhookSecret: return "my-secret"
                default: return nil
                }
            },
            httpSender: { request, _ in
                let currentAttempt = attemptsBox.withLock { count -> Int in
                    count += 1
                    return count
                }
                #expect(request.httpMethod == "POST")
                #expect(request.url?.absoluteString == validURL)
                if currentAttempt == 1 {
                    return HTTPByteResponse(statusCode: 503, etag: nil, data: Data("busy".utf8))
                }
                return HTTPByteResponse(statusCode: 200, etag: nil, data: Data(#"{"code":0,"msg":"ok"}"#.utf8))
            },
            sleepProvider: { _ in }
        )

        let cfg = ColabLarkWebhookConfig(enabled: true, notifyOnSniperAcquire: true, notifyOnManualAcquire: false, notifyOnRuntimeReady: true)
        let acquiredEvent = ColabLarkWebhookEvent(
            kind: .gpuAcquired,
            runID: 7,
            slotAlias: "LLM",
            accelerator: .a100,
            measuredVRAMGB: 80,
            recipe: .llm,
            modelDisplayName: "Qwen3-32B",
            wasAcquiredBySniper: true
        )

        // First call retries after 503 and succeeds on attempt 2.
        let r1 = await notifier.send(event: acquiredEvent, config: cfg)
        #expect((try? r1.get()) != nil)
        #expect(attemptsBox.withLock { $0 } == 2)

        // Duplicate (runID=7, gpuAcquired) is deduplicated (0 extra HTTP calls).
        let r2 = await notifier.send(event: acquiredEvent, config: cfg)
        #expect((try? r2.get()) != nil)
        #expect(attemptsBox.withLock { $0 } == 2)

        // Follow-up (runID=7, runtimeReady) IS delivered (1 extra HTTP call).
        let readyEvent = ColabLarkWebhookEvent(
            kind: .runtimeReady,
            runID: 7,
            slotAlias: "LLM",
            accelerator: .a100,
            measuredVRAMGB: 80,
            recipe: .llm,
            modelDisplayName: "Qwen3-32B",
            wasAcquiredBySniper: true,
            localAccessURL: "http://127.0.0.1:8000"
        )
        let r3 = await notifier.send(event: readyEvent, config: cfg)
        #expect((try? r3.get()) != nil)
        #expect(attemptsBox.withLock { $0 } == 3)

        // Non-retryable signature failure fails fast on attempt 1.
        let failFastAttempts = OSAllocatedUnfairLock(initialState: 0)
        let badSigNotifier = ComputeLarkWebhookNotifier(
            secretProvider: { $0 == .larkWebhookURL ? validURL : "bad" },
            httpSender: { _, _ in
                failFastAttempts.withLock { $0 += 1 }
                return HTTPByteResponse(statusCode: 200, etag: nil, data: Data(#"{"code":19021,"msg":"sign match fail"}"#.utf8))
            },
            sleepProvider: { _ in }
        )
        let failRes = await badSigNotifier.send(event: acquiredEvent, config: cfg)
        guard case .failure(.larkAPIRejected(let errCode, _)) = failRes else {
            Issue.record("Expected larkAPIRejected")
            return
        }
        #expect(errCode == 19021)
        #expect(failFastAttempts.withLock { $0 } == 1)
    }

    // MARK: - 5. End-to-End Sniper Grab -> Lark Webhook Delivery + 0600 Secret Storage

    @Test("Sniper GPU grab pushes gpu_acquired and runtime_ready cards to Lark Webhook end-to-end")
    func testSniperAcquisitionTriggersLarkWebhookEndToEnd() async throws {
        let tempDir = try makeShortTempDir(prefix: "hmcp-e2e")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let validURL = "https://open.larksuite.com/open-apis/bot/v2/hook/abcdef01-2345-6789-abcd-ef0123456789"
        let capturedBodies = OSAllocatedUnfairLock<[Data]>(initialState: [])

        let notifier = ComputeLarkWebhookNotifier(
            secretProvider: { key in
                switch key {
                case .larkWebhookURL: return validURL
                case .larkWebhookSecret: return "e2e-signing-secret"
                default: return nil
                }
            },
            httpSender: { request, _ in
                if let body = request.httpBody {
                    capturedBodies.withLock { $0.append(body) }
                }
                return HTTPByteResponse(statusCode: 200, etag: nil, data: Data(#"{"code":0,"msg":"ok"}"#.utf8))
            },
            sleepProvider: { _ in }
        )

        let backend = MockComputeBackendService(simulatedDelayMs: 5)
        let vm = await makeTestComputeVM(backend: backend, notifier: notifier, tempDir: tempDir)

        await MainActor.run {
            vm.sniperTickDuration = .milliseconds(20)
            vm.larkWebhookConfig = ColabLarkWebhookConfig(
                enabled: true,
                notifyOnSniperAcquire: true,
                notifyOnManualAcquire: false,
                notifyOnRuntimeReady: true,
                proxyRoute: .systemDirect
            )
            vm.setMountDrive(false)
        }
        await vm.bootstrapIfNeeded()

        await MainActor.run {
            vm.startImmediateSniper()
            vm.triggerSniperNow()
        }

        // Wait up to 5s for sniper acquisition + bootstrap + ready + both webhook pushes.
        for _ in 0..<100 {
            let count = capturedBodies.withLock { $0.count }
            if count >= 2 { break }
            try await Task.sleep(for: .milliseconds(50))
        }

        let payloads = capturedBodies.withLock { $0 }
        try #require(payloads.count == 2, "Expected gpu_acquired + runtime_ready webhook cards, got \(payloads.count)")

        let firstJSON = try decodeJSON(payloads[0])
        let firstTitle = try #require(firstJSON["card"]?["header"]?["title"]?["content"]?.stringValue)
        #expect(firstTitle.contains("抢卡成功"))
        #expect(firstJSON["sign"]?.stringValue?.isEmpty == false)

        let secondJSON = try decodeJSON(payloads[1])
        let secondBody = try #require(secondJSON["card"]?["elements"]?.arrayValue?.first?["text"]?["content"]?.stringValue)
        #expect(secondBody.contains("http://127.0.0.1:"))

        await vm.shutdownLocalSubprocessesOnAppTerminate()

        // Verify ComputeSecretStore stores Lark credentials with 0600 permissions.
        let store = ComputeSecretStore(paths: AppSupportPaths(rootURL: tempDir))
        try await store.setToken(validURL, for: .larkWebhookURL)
        try await store.setToken("e2e-signing-secret", for: .larkWebhookSecret)
        #expect(try await store.tokenAsync(for: .larkWebhookURL) == validURL)
        #expect(try await store.tokenAsync(for: .larkWebhookSecret) == "e2e-signing-secret")
        var st = stat()
        #expect(lstat(store.fileURL.path, &st) == 0)
        #expect((st.st_mode & 0o777) == 0o600)
    }

    @Test("MCP colab_status & colab_drive_consent expose Drive auth URL only while awaitingUserConsent and clear it on linkExpired/timedOut/skipped")
    func testMCPDriveAuthURLOnlyExposedWhileAwaitingConsent() async throws {
        let tempDir = try makeShortTempDir(prefix: "hmcp-drive")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let backend = MockComputeBackendService(simulatedDelayMs: 2)
        await backend.setDriveMountConfirmResultQueue([
            ComputeDriveMountResult(isMounted: false, mountPoint: nil, verifiedViaProcMounts: false, hasMyDriveDirectory: false)
        ])
        let vm = await makeTestComputeVM(backend: backend, tempDir: tempDir)
        await vm.bootstrapIfNeeded()
        await MainActor.run {
            vm.selectRecipe(.comfyui)
            vm.setMountDrive(true)
            vm.setCloudflareEnabled(false)
            vm.requestStartRun()
        }

        for _ in 0..<150 {
            let ready = await MainActor.run {
                if case .awaitingUserConsent = vm.driveConsentMachine.state { return true }
                return false
            }
            if ready { break }
            try await Task.sleep(for: .milliseconds(10))
        }

        let provider = ComputeMCPToolProvider(viewModel: vm)

        func callJSON(_ name: String, args: [String: MCPJSONValue] = [:]) async throws -> MCPJSONValue {
            let res = try #require(await provider.callTool(name: name, arguments: args))
            let text = try #require(res.content.first?.text)
            #expect(!res.isError, "Tool \(name) returned unexpected error: \(text)")
            return try decodeJSON(Data(text.utf8))
        }

        // 1. In .awaitingUserConsent: URL MUST be present
        let awaitingConsent = try await callJSON("colab_drive_consent", args: ["action": .string("status")])
        #expect(awaitingConsent["drive_consent_state"] == .string("awaiting_user_consent"))
        #expect(awaitingConsent["authorization_url"]?.stringValue?.isEmpty == false)

        // 2. Failed verification -> .linkExpired: dead URL MUST be omitted
        _ = try await callJSON("colab_drive_consent", args: ["action": .string("confirm")])
        for _ in 0..<150 {
            let expired = await MainActor.run {
                if case .linkExpired = vm.driveConsentMachine.state { return true }
                return false
            }
            if expired { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let expiredConsent = try await callJSON("colab_drive_consent", args: ["action": .string("status")])
        #expect(expiredConsent["authorization_url"] == nil, "Expired Drive consent must not expose dead authorization_url")
        let expiredStatus = try await callJSON("colab_get_status")
        #expect(expiredStatus["slots"]?.arrayValue?.first?["drive_authorization_url"] == nil)

        // 3. Timeout -> skip_drive: state transitions timed_out -> skipped and URL stays nil
        await MainActor.run {
            vm.applyDriveConsentEventForTesting(.countdownExpired(generation: vm.driveConsentMachine.activeGeneration))
        }
        for _ in 0..<150 {
            let failed = await MainActor.run {
                if case .workloadFailed(_, _, .driveMountTimedOut, _) = vm.pipelineMachine.state { return true }
                return false
            }
            if failed { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        _ = try await callJSON("colab_retry_or_reset", args: ["action": .string("skip_drive")])
        let skippedConsent = try await callJSON("colab_drive_consent", args: ["action": .string("status")])
        #expect(skippedConsent["drive_consent_state"] == .string("skipped"))
        #expect(skippedConsent["authorization_url"] == nil)

        await vm.shutdownLocalSubprocessesOnAppTerminate()
    }
}
