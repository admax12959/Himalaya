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

        // 6) Multi-platform webhook configure via MCP never leaks URL/secret
        let whCfg = try #require(await provider.callTool(name: "colab_lark_webhook", arguments: [
            "action": .string("configure"),
            "provider": .string("discord"),
            "enabled": .bool(true),
            "notify_on_sniper_acquire": .bool(true),
            "notify_on_manual_acquire": .bool(true),
            "notify_on_runtime_ready": .bool(false),
            "notify_on_reclaim": .bool(true),
            "notify_on_error": .bool(false),
            "proxy_route": .string("followAppProxy")
        ]))
        #expect(!whCfg.isError)
        let whJSON = try decodeJSON(Data(whCfg.content[0].text.utf8))
        #expect(whJSON["provider"] == .string("discord"))
        #expect(whJSON["enabled"] == .bool(true))
        #expect(whJSON["notify_on_manual_acquire"] == .bool(true))
        #expect(whJSON["notify_on_runtime_ready"] == .bool(false))
        #expect(whJSON["notify_on_reclaim"] == .bool(true))
        #expect(whJSON["notify_on_error"] == .bool(false))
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

    // MARK: - 6. Multi-Platform Webhook Validators, Signatures, Payloads & Event Filters

    @Test("Multi-platform Webhook URL validator strictly enforces Discord, WeCom, DingTalk, and Lark official endpoints")
    func testMultiPlatformWebhookURLValidators() {
        let validDiscord = "https://discord.com/api/webhooks/123456789012345678/AbCdEfGhIjKlMnOpQrStUvWxYz0123456789_-"
        let validDiscordThread = "https://discordapp.com/api/v10/webhooks/123456789012345678/AbCdEfGhIjKlMnOpQrStUvWxYz0123456789_-?thread_id=987654321098765432&wait=true"
        let validWeCom = "https://qyapi.weixin.qq.com/cgi-bin/webhook/send?key=11111111-2222-3333-4444-555555555555"
        let validDingTalk = "https://oapi.dingtalk.com/robot/send?access_token=abcdef0123456789abcdef0123456789"

        #expect(ColabLarkWebhookURLValidator.detectProvider(for: validDiscord) == .discord)
        #expect(ColabLarkWebhookURLValidator.detectProvider(for: validDiscordThread) == .discord)
        #expect(ColabLarkWebhookURLValidator.detectProvider(for: validWeCom) == .wecom)
        #expect(ColabLarkWebhookURLValidator.detectProvider(for: validDingTalk) == .dingtalk)

        // Cross-provider mismatch must be rejected fail-closed.
        if case .success = ColabLarkWebhookURLValidator.validate(validDiscord, for: .lark) {
            Issue.record("Discord URL must fail Lark provider validation")
        }
        if case .success = ColabLarkWebhookURLValidator.validate(validWeCom, for: .dingtalk) {
            Issue.record("WeCom URL must fail DingTalk provider validation")
        }

        let invalidURLs = [
            "http://discord.com/api/webhooks/123456789012345678/AbCdEfGhIjKlMnOpQrStUvWxYz0123456789",
            "https://discord.com/api/webhooks/notdigits/AbCdEfGhIjKlMnOpQrStUvWxYz0123456789",
            "https://discord.com/api/webhooks/123456789012345678/short",
            "https://discord.com/api/webhooks/123456789012345678/AbCdEfGhIjKlMnOpQrStUvWxYz0123456789?evil=1",
            "https://qyapi.weixin.qq.com/cgi-bin/webhook/send?key=11111111-2222&extra=1",
            "https://qyapi.weixin.qq.com/cgi-bin/webhook/other?key=11111111-2222",
            "https://oapi.dingtalk.com/robot/send?access_token=abcdef0123456789&timestamp=123",
            "https://oapi.dingtalk.com/other?access_token=abcdef0123456789",
            "https://webhook.evil.example/api/webhooks/123456789012345678/AbCdEfGhIjKlMnOpQrStUvWxYz0123456789"
        ]
        for raw in invalidURLs {
            if case .success = ColabLarkWebhookURLValidator.validateAnySupportedProvider(raw) {
                Issue.record("Expected invalid multi-platform webhook URL to be rejected: \(raw)")
            }
        }
    }

    @Test("Discord, WeCom, and DingTalk payload builders, DingTalk HMAC query signing, and response parsers match platform contracts")
    func testMultiPlatformPayloadsSigningAndResponses() throws {
        let ts: Int64 = 1_700_000_000
        let reclaimEvent = ColabLarkWebhookEvent(
            kind: .sessionReclaimed,
            runID: 19,
            slotAlias: "LLM",
            accountEmail: "dev@example.com",
            accelerator: .g4,
            measuredVRAMGB: 95.6,
            runtimeRegion: "us-east5",
            recipe: .llm,
            modelDisplayName: "Qwen4-35B",
            wasAcquiredBySniper: true,
            eventSummary: "Colab 远端实例已被回收或释放 (404)",
            detailMessage: "endpoint=gpu-g4-test",
            durationSeconds: 3725,
            costCU: 12.34,
            timestamp: Date(timeIntervalSince1970: TimeInterval(ts))
        )

        // 1) Discord Embed payload + HTTP 204 No Content response
        let discordBody = try ColabLarkWebhookPayloadBuilder.buildRequestBody(
            event: reclaimEvent,
            provider: .discord,
            secret: "ignored-by-discord",
            timestampSeconds: ts
        )
        let discordJSON = try decodeJSON(discordBody)
        #expect(discordJSON["username"] == .string("Himalaya"))
        let embed = try #require(discordJSON["embeds"]?.arrayValue?.first)
        #expect(embed["title"]?.stringValue?.contains("已回收") == true)
        #expect(embed["color"] == .int(0xF59E0B))
        let embedFields = try #require(embed["fields"]?.arrayValue)
        #expect(embedFields.contains { $0["value"]?.stringValue?.contains("404") == true })
        #expect(embedFields.contains { $0["value"]?.stringValue == "12.34 CU" })
        #expect((try? ColabLarkWebhookPayloadBuilder.parseResponse(statusCode: 204, data: Data(), provider: .discord).get()) != nil)
        #expect((try? ColabLarkWebhookPayloadBuilder.parseResponse(statusCode: 200, data: Data(#"{"id":"123"}"#.utf8), provider: .discord).get()) != nil)

        // 2) WeCom Markdown payload + errcode parsing + 45009 retryability
        let wecomBody = try ColabLarkWebhookPayloadBuilder.buildRequestBody(
            event: reclaimEvent,
            provider: .wecom,
            timestampSeconds: ts
        )
        let wecomJSON = try decodeJSON(wecomBody)
        #expect(wecomJSON["msgtype"] == .string("markdown"))
        let wecomContent = try #require(wecomJSON["markdown"]?["content"]?.stringValue)
        #expect(wecomContent.contains("已回收"))
        #expect(wecomContent.contains("1h 2m"))
        #expect((try? ColabLarkWebhookPayloadBuilder.parseResponse(statusCode: 200, data: Data(#"{"errcode":0,"errmsg":"ok"}"#.utf8), provider: .wecom).get()) != nil)
        let wecomRateLimit = ColabLarkWebhookPayloadBuilder.parseResponse(statusCode: 200, data: Data(#"{"errcode":45009,"errmsg":"freq out of limit"}"#.utf8), provider: .wecom)
        guard case .failure(let wecomErr) = wecomRateLimit else {
            Issue.record("Expected WeCom errcode 45009 failure")
            return
        }
        #expect(wecomErr.isRetryable == true)

        // 3) DingTalk Markdown payload + HMAC-SHA256 millisecond timestamp query signing + 130101 retryability
        let dingBase = try #require(URL(string: "https://oapi.dingtalk.com/robot/send?access_token=abcdef0123456789abcdef0123456789"))
        let secret = "SECtest-dingtalk-secret"
        let signedURL = ColabLarkWebhookPayloadBuilder.signedRequestURL(
            baseURL: dingBase,
            provider: .dingtalk,
            secret: secret,
            timestampSeconds: ts
        )
        let tsMs = ts * 1000
        let expectedMAC = HMAC<SHA256>.authenticationCode(
            for: Data("\(tsMs)\n\(secret)".utf8),
            using: SymmetricKey(data: Data(secret.utf8))
        )
        let expectedSign = Data(expectedMAC).base64EncodedString()
        #expect(ColabLarkWebhookPayloadBuilder.computeDingTalkSignature(timestampMilliseconds: tsMs, secret: secret) == expectedSign)
        let expectedEncoded = ColabLarkWebhookPayloadBuilder.percentEncodeQueryValue(expectedSign)
        #expect(signedURL.absoluteString.contains("timestamp=\(tsMs)"))
        #expect(signedURL.absoluteString.contains("sign=\(expectedEncoded)"))

        let dingBody = try ColabLarkWebhookPayloadBuilder.buildRequestBody(
            event: reclaimEvent,
            provider: .dingtalk,
            secret: secret,
            timestampSeconds: ts
        )
        let dingJSON = try decodeJSON(dingBody)
        #expect(dingJSON["msgtype"] == .string("markdown"))
        #expect(dingJSON["markdown"]?["title"]?.stringValue?.contains("Himalaya") == true)
        #expect((try? ColabLarkWebhookPayloadBuilder.parseResponse(statusCode: 200, data: Data(#"{"errcode":0,"errmsg":"ok"}"#.utf8), provider: .dingtalk).get()) != nil)
        let dingRateLimit = ColabLarkWebhookPayloadBuilder.parseResponse(statusCode: 200, data: Data(#"{"errcode":130101,"errmsg":"too many messages"}"#.utf8), provider: .dingtalk)
        guard case .failure(let dingErr) = dingRateLimit else {
            Issue.record("Expected DingTalk errcode 130101 failure")
            return
        }
        #expect(dingErr.isRetryable == true)
    }

    @Test("ColabLarkWebhookConfig decodes legacy JSON safely and honors per-event toggles independently")
    func testWebhookConfigLegacyDecodeAndEventMatrix() throws {
        // Legacy persisted JSON without provider/notifyOnReclaim/notifyOnError defaults safely.
        let legacyJSON = Data(#"{"enabled":true,"notifyOnSniperAcquire":true,"notifyOnManualAcquire":false,"notifyOnRuntimeReady":true,"proxyRoute":"systemDirect"}"#.utf8)
        let decoded = try JSONDecoder().decode(ColabLarkWebhookConfig.self, from: legacyJSON)
        #expect(decoded.provider == .lark)
        #expect(decoded.notifyOnReclaim == true)
        #expect(decoded.notifyOnError == true)

        // Independent toggle gating
        let reclaimOnly = ColabLarkWebhookConfig(
            provider: .discord,
            enabled: true,
            notifyOnSniperAcquire: false,
            notifyOnManualAcquire: false,
            notifyOnRuntimeReady: false,
            notifyOnReclaim: true,
            notifyOnError: false
        )
        #expect(reclaimOnly.shouldNotify(eventKind: .gpuAcquired, wasAcquiredBySniper: true) == false)
        #expect(reclaimOnly.shouldNotify(eventKind: .runtimeReady, wasAcquiredBySniper: true) == false)
        #expect(reclaimOnly.shouldNotify(eventKind: .sessionReclaimed, wasAcquiredBySniper: true) == true)
        #expect(reclaimOnly.shouldNotify(eventKind: .runtimeError, wasAcquiredBySniper: true) == false)

        let errorOnly = ColabLarkWebhookConfig(
            provider: .wecom,
            enabled: true,
            notifyOnSniperAcquire: false,
            notifyOnManualAcquire: false,
            notifyOnRuntimeReady: false,
            notifyOnReclaim: false,
            notifyOnError: true
        )
        #expect(errorOnly.shouldNotify(eventKind: .sessionReclaimed, wasAcquiredBySniper: false) == false)
        #expect(errorOnly.shouldNotify(eventKind: .runtimeError, wasAcquiredBySniper: false) == true)
    }

    @Test("ComputeViewModel pushes Discord error notification on workload failure while suppressing routine Sniper 503 retries")
    func testWebhookErrorDeliveryAndSniper503AntiSpam() async throws {
        let tempDir = try makeShortTempDir(prefix: "hwh-err")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let discordURL = "https://discord.com/api/webhooks/123456789012345678/AbCdEfGhIjKlMnOpQrStUvWxYz0123456789_-"
        let capturedPayloads = OSAllocatedUnfairLock<[Data]>(initialState: [])

        let notifier = ComputeLarkWebhookNotifier(
            secretProvider: { key in
                key == .larkWebhookURL ? discordURL : nil
            },
            httpSender: { request, _ in
                #expect(request.url?.absoluteString == discordURL)
                if let body = request.httpBody {
                    capturedPayloads.withLock { $0.append(body) }
                }
                return HTTPByteResponse(statusCode: 204, etag: nil, data: Data())
            },
            sleepProvider: { _ in }
        )

        let backend = MockComputeBackendService(simulatedDelayMs: 5)
        await backend.setAllocateErrorQueue([.allocationCapacity503, .allocationCapacity503])
        let vm = await makeTestComputeVM(backend: backend, notifier: notifier, tempDir: tempDir)

        await MainActor.run {
            vm.sniperTickDuration = .milliseconds(25)
            vm.larkWebhookConfig = ColabLarkWebhookConfig(
                provider: .discord,
                enabled: true,
                notifyOnSniperAcquire: false,
                notifyOnManualAcquire: false,
                notifyOnRuntimeReady: false,
                notifyOnReclaim: true,
                notifyOnError: true,
                proxyRoute: .systemDirect
            )
            vm.setMountDrive(false)
            vm.setCloudflareEnabled(false)
        }
        await vm.bootstrapIfNeeded()

        // 1) Sniper hits routine 503 capacity misses -> must NOT spam runtimeError webhooks.
        await MainActor.run {
            vm.startImmediateSniper()
            vm.triggerSniperNow()
        }
        for _ in 0..<80 {
            let waiting = await MainActor.run { vm.sniperMachine.state.isWaiting }
            if waiting { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        try await Task.sleep(for: .milliseconds(120))
        #expect(capturedPayloads.withLock { $0.count } == 0, "Routine Sniper 503 retries must not trigger error webhooks")

        await MainActor.run { vm.cancelSniper() }

        // 2) Workload failure (GPU allocated & billing, Drive mount timed out) MUST push an error notification.
        await backend.setAllocateErrorQueue([])
        await backend.setDriveMountConfirmResultQueue([
            ComputeDriveMountResult(isMounted: false, mountPoint: nil, verifiedViaProcMounts: false, hasMyDriveDirectory: false)
        ])
        await MainActor.run {
            vm.selectRecipe(.comfyui)
            vm.setMountDrive(true)
            vm.requestStartRun()
        }
        for _ in 0..<150 {
            let awaiting = await MainActor.run {
                if case .awaitingUserConsent = vm.driveConsentMachine.state { return true }
                return false
            }
            if awaiting { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        await MainActor.run {
            vm.applyDriveConsentEventForTesting(.countdownExpired(generation: vm.driveConsentMachine.activeGeneration))
        }
        for _ in 0..<100 {
            if capturedPayloads.withLock({ $0.count }) >= 1 { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let payloads = capturedPayloads.withLock { $0 }
        try #require(payloads.count == 1, "Expected exactly 1 Discord runtime_error notification, got \(payloads.count)")
        let errJSON = try decodeJSON(payloads[0])
        let embed = try #require(errJSON["embeds"]?.arrayValue?.first)
        #expect(embed["title"]?.stringValue?.contains("出现异常") == true)
        #expect(embed["color"] == .int(0xEF4444))

        await vm.shutdownLocalSubprocessesOnAppTerminate()
    }

    @Test("ComputeViewModel pushes WeCom reclaim notification on 404 session loss and excludes manual stop")
    func testWebhookReclaimDeliveryAndManualStopExclusion() async throws {
        let tempDir = try makeShortTempDir(prefix: "hwh-rec")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let wecomURL = "https://qyapi.weixin.qq.com/cgi-bin/webhook/send?key=11111111-2222-3333-4444-555555555555"
        let capturedPayloads = OSAllocatedUnfairLock<[Data]>(initialState: [])

        let notifier = ComputeLarkWebhookNotifier(
            secretProvider: { key in
                key == .larkWebhookURL ? wecomURL : nil
            },
            httpSender: { request, _ in
                #expect(request.url?.absoluteString == wecomURL)
                if let body = request.httpBody {
                    capturedPayloads.withLock { $0.append(body) }
                }
                return HTTPByteResponse(statusCode: 200, etag: nil, data: Data(#"{"errcode":0,"errmsg":"ok"}"#.utf8))
            },
            sleepProvider: { _ in }
        )

        let backend = MockComputeBackendService(simulatedDelayMs: 5)
        let vm = await makeTestComputeVM(backend: backend, notifier: notifier, tempDir: tempDir)

        await MainActor.run {
            vm.larkWebhookConfig = ColabLarkWebhookConfig(
                provider: .wecom,
                enabled: true,
                notifyOnSniperAcquire: false,
                notifyOnManualAcquire: false,
                notifyOnRuntimeReady: false,
                notifyOnReclaim: true,
                notifyOnError: false,
                proxyRoute: .systemDirect
            )
            vm.setMountDrive(false)
            vm.setCloudflareEnabled(false)
        }
        await vm.bootstrapIfNeeded()

        // 1) Start normally and manually stop -> MUST NOT trigger reclaim webhook.
        await MainActor.run { vm.requestStartRun() }
        for _ in 0..<150 {
            let isReady = await MainActor.run {
                if case .ready = vm.pipelineMachine.state { return true }
                return false
            }
            if isReady { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        let manualEndpoint = try await MainActor.run { try #require(vm.pipelineMachine.activeEndpoint) }
        await MainActor.run {
            let token = UserReleaseToken(source: .stopConfirmationSheet, endpoint: manualEndpoint)
            vm.stopSlot(vm.selectedSlotID, token: token, reason: .manualStop, saveToDrive: false)
        }
        for _ in 0..<150 {
            let done = await MainActor.run {
                switch vm.pipelineMachine.state {
                case .receipt, .idle: true
                default: false
                }
            }
            if done { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        try await Task.sleep(for: .milliseconds(100))
        #expect(capturedPayloads.withLock { $0.count } == 0, "Manual stop must NOT emit a reclaim webhook")

        await MainActor.run { vm.resetFromTerminalState() }

        // 2) Auto-stop protection (idleTimeout) -> MUST emit WeCom reclaim notification.
        await MainActor.run { vm.requestStartRun() }
        for _ in 0..<150 {
            let isReady = await MainActor.run {
                if case .ready = vm.pipelineMachine.state { return true }
                return false
            }
            if isReady { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        let idleEndpoint = try await MainActor.run { try #require(vm.pipelineMachine.activeEndpoint) }
        await MainActor.run {
            let token = UserReleaseToken(source: .explicitGuardShutdown, endpoint: idleEndpoint)
            vm.stopSlot(vm.selectedSlotID, token: token, reason: .idleTimeout, saveToDrive: false)
        }
        for _ in 0..<150 {
            if capturedPayloads.withLock({ $0.count }) >= 1 { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let afterAutoStop = capturedPayloads.withLock { $0 }
        try #require(afterAutoStop.count == 1, "Expected 1 WeCom reclaim notification on idle auto-stop, got \(afterAutoStop.count)")
        let autoStopJSON = try decodeJSON(afterAutoStop[0])
        let autoStopContent = try #require(autoStopJSON["markdown"]?["content"]?.stringValue)
        #expect(autoStopContent.contains("闲置超时"))

        for _ in 0..<150 {
            let done = await MainActor.run {
                switch vm.pipelineMachine.state {
                case .receipt, .idle: true
                default: false
                }
            }
            if done { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        await MainActor.run { vm.resetFromTerminalState() }

        // 3) Remote 404 session loss -> MUST emit WeCom reclaim notification.
        await backend.setSSHTunnelErrorQueue([.sessionLost404])
        await MainActor.run { vm.requestStartRun() }
        for _ in 0..<150 {
            if capturedPayloads.withLock({ $0.count }) >= 2 { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let payloads = capturedPayloads.withLock { $0 }
        try #require(payloads.count == 2, "Expected 2 total WeCom session_reclaimed webhooks, got \(payloads.count)")
        let recJSON = try decodeJSON(payloads[1])
        #expect(recJSON["msgtype"] == .string("markdown"))
        let content = try #require(recJSON["markdown"]?["content"]?.stringValue)
        #expect(content.contains("已回收"))
        #expect(content.contains("404"))

        await vm.shutdownLocalSubprocessesOnAppTerminate()
    }
}
