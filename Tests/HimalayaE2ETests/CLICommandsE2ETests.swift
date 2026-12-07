import Darwin
import Foundation
import Testing
import HimalayaCore
import HimalayaInfra

@Suite("Headless CLI Commands E2E Tests (Zero Host Mutation, Zero External Network)", .serialized)
struct CLICommandsE2ETests {
    private static func locateHimalayaExecutable() throws -> URL {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // HimalayaE2ETests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // repo root
        let candidates = [
            repoRoot.appendingPathComponent(".build/debug/Himalaya", isDirectory: false),
            repoRoot.appendingPathComponent(".build/arm64-apple-macosx/debug/Himalaya", isDirectory: false),
            repoRoot.appendingPathComponent(".build/x86_64-apple-macosx/debug/Himalaya", isDirectory: false)
        ]
        let fm = FileManager.default
        for candidate in candidates where fm.isExecutableFile(atPath: candidate.path) {
            return candidate
        }
        throw NSError(
            domain: "CLICommandsE2ETests",
            code: 1,
            userInfo: [NSLocalizedDescriptionKey: "Compiled Himalaya executable not found under .build/debug/Himalaya"]
        )
    }

    private static func allocateClosedLoopbackPort() throws -> Int {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        defer { _ = Darwin.close(fd) }

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        addr.sin_port = 0

        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sptr in
                Darwin.bind(fd, sptr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }

        var bound = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameResult = withUnsafeMutablePointer(to: &bound) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sptr in
                Darwin.getsockname(fd, sptr, &len)
            }
        }
        guard nameResult == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        return Int(UInt16(bigEndian: bound.sin_port))
    }

    private static func makeTempDir(prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static func runCLI(_ args: [String]) async throws -> SubprocessOutput {
        let executable = try locateHimalayaExecutable()
        return await AsyncProcessRunner.run(
            executable: executable,
            arguments: args,
            timeout: .seconds(20)
        )
    }

    // MARK: - --cli-env

    @Test("--cli-env emits POSIX sh and Fish statements for mixed, split, socks5Only, and direct topologies without creating disk logs")
    func cliEnvTopologiesAndShellEvaluation() async throws {
        let tempDir = try Self.makeTempDir(prefix: "himalaya-cli-env")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let paths = AppSupportPaths(rootURL: tempDir)
        let port = try Self.allocateClosedLoopbackPort()

        // 1. Mixed external proxy (default sh + explicit fish)
        let mixedConfig = ProxyConfig(
            routingMode: .externalProxy,
            preset: .clashVerge,
            portMode: .mixed,
            host: "127.0.0.1",
            mixedPort: port,
            socksPort: port,
            httpPort: port,
            httpsPort: port,
            noProxy: "localhost,127.0.0.1,::1"
        )
        try AtomicFileStore.writeJSON(mixedConfig, to: paths.configURL, permissions: 0o600)

        let shOut = try await Self.runCLI(["--cli-env", "--app-support-dir", tempDir.path])
        #expect(shOut.exitCode == 0, "stderr: \(shOut.stderr)")
        #expect(shOut.stdout.contains("export HTTP_PROXY='http://127.0.0.1:\(port)'"))
        #expect(shOut.stdout.contains("export HTTPS_PROXY='http://127.0.0.1:\(port)'"))
        #expect(shOut.stdout.contains("export ALL_PROXY='socks5h://127.0.0.1:\(port)'"))
        #expect(shOut.stdout.contains("export NO_PROXY='localhost,127.0.0.1,::1'"))
        #expect(shOut.stdout.contains("export http_proxy='http://127.0.0.1:\(port)'"))
        #expect(shOut.stdout.contains("export https_proxy='http://127.0.0.1:\(port)'"))
        #expect(shOut.stdout.contains("export all_proxy='socks5h://127.0.0.1:\(port)'"))
        #expect(shOut.stdout.contains("export no_proxy='localhost,127.0.0.1,::1'"))
        #expect(shOut.stdout.contains("export NODE_USE_ENV_PROXY='1'"))

        // Evaluate emitted POSIX script directly in /bin/sh to verify zero quoting/syntax errors.
        let evalOut = await AsyncProcessRunner.run(
            executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "\(shOut.stdout)\nprintf '%s|%s|%s' \"$HTTP_PROXY\" \"$ALL_PROXY\" \"$no_proxy\""],
            timeout: .seconds(10)
        )
        #expect(evalOut.exitCode == 0, "POSIX eval failed: \(evalOut.stderr)")
        #expect(evalOut.stdout == "http://127.0.0.1:\(port)|socks5h://127.0.0.1:\(port)|localhost,127.0.0.1,::1")

        let fishOut = try await Self.runCLI(["--cli-env", "--shell", "fish", "--app-support-dir", tempDir.path])
        #expect(fishOut.exitCode == 0, "stderr: \(fishOut.stderr)")
        #expect(fishOut.stdout.contains("set -gx HTTP_PROXY 'http://127.0.0.1:\(port)'"))
        #expect(fishOut.stdout.contains("set -gx ALL_PROXY 'socks5h://127.0.0.1:\(port)'"))
        #expect(fishOut.stdout.contains("set -gx no_proxy 'localhost,127.0.0.1,::1'"))

        // 2. SOCKS5-only mode exports ALL_PROXY/NO_PROXY and unsets HTTP proxy vars
        let socksOnlyConfig = ProxyConfig(
            routingMode: .externalProxy,
            preset: .custom,
            portMode: .socks5Only,
            host: "127.0.0.1",
            mixedPort: port,
            socksPort: port,
            httpPort: 0,
            httpsPort: 0,
            noProxy: "localhost,127.0.0.1"
        )
        try AtomicFileStore.writeJSON(socksOnlyConfig, to: paths.configURL, permissions: 0o600)

        let socksShOut = try await Self.runCLI(["--cli-env", "--shell=sh", "--app-support-dir=\(tempDir.path)"])
        #expect(socksShOut.exitCode == 0, "stderr: \(socksShOut.stderr)")
        #expect(socksShOut.stdout.contains("export ALL_PROXY='socks5h://127.0.0.1:\(port)'"))
        #expect(!socksShOut.stdout.contains("export HTTP_PROXY="))
        #expect(socksShOut.stdout.contains("unset HTTP_PROXY HTTPS_PROXY http_proxy https_proxy NODE_USE_ENV_PROXY"))

        // 3. Direct mode emits unset / set -e cleanup statements
        let directConfig = ProxyConfig(routingMode: .direct, host: "", mixedPort: 0)
        try AtomicFileStore.writeJSON(directConfig, to: paths.configURL, permissions: 0o600)

        let directShOut = try await Self.runCLI(["--cli-env", "--app-support-dir", tempDir.path])
        #expect(directShOut.exitCode == 0, "stderr: \(directShOut.stderr)")
        #expect(directShOut.stdout.contains("unset HTTP_PROXY HTTPS_PROXY ALL_PROXY NO_PROXY http_proxy https_proxy all_proxy no_proxy"))

        let directFishOut = try await Self.runCLI(["--cli-env", "--shell", "fish", "--app-support-dir", tempDir.path])
        #expect(directFishOut.exitCode == 0, "stderr: \(directFishOut.stderr)")
        #expect(directFishOut.stdout.contains("set -e HTTP_PROXY HTTPS_PROXY ALL_PROXY NO_PROXY http_proxy https_proxy all_proxy no_proxy"))

        // 4. Invalid proxy config exits 1 with empty stdout (safe for eval)
        let invalidConfig = ProxyConfig(routingMode: .externalProxy, portMode: .mixed, host: "", mixedPort: 0)
        try AtomicFileStore.writeJSON(invalidConfig, to: paths.configURL, permissions: 0o600)
        let invalidConfigOut = try await Self.runCLI(["--cli-env", "--app-support-dir", tempDir.path])
        #expect(invalidConfigOut.exitCode == 1)
        #expect(invalidConfigOut.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        #expect(!invalidConfigOut.stderr.isEmpty)

        // 5. Invalid CLI arguments exit 2 with empty stdout
        let badShellOut = try await Self.runCLI(["--cli-env", "--shell", "tcsh", "--app-support-dir", tempDir.path])
        #expect(badShellOut.exitCode == 2)
        #expect(badShellOut.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

        // 6. Zero disk log pollution
        #expect(!FileManager.default.fileExists(atPath: paths.appLogURL.path))
    }

    // MARK: - --cli-doctor

    @Test("--cli-doctor runs read-only isolated diagnostics with deterministic JSON, plain-text summary, and exit codes")
    func cliDoctorIsolatedOfflineDiagnostics() async throws {
        let tempDir = try Self.makeTempDir(prefix: "himalaya-cli-doctor")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let paths = AppSupportPaths(rootURL: tempDir)
        let closedPort = try Self.allocateClosedLoopbackPort()
        let unreachableConfig = ProxyConfig(
            routingMode: .externalProxy,
            preset: .custom,
            portMode: .mixed,
            host: "127.0.0.1",
            mixedPort: closedPort,
            socksPort: closedPort,
            httpPort: closedPort,
            httpsPort: closedPort
        )
        try AtomicFileStore.writeJSON(unreachableConfig, to: paths.configURL, permissions: 0o600)

        // 1. JSON mode with unreachable loopback proxy -> exit 1, 5 probes, P1 fail, P2/P3 skipped fail-closed, P5 pass
        let jsonOut = try await Self.runCLI([
            "--cli-doctor",
            "--json",
            "--app-support-dir", tempDir.path,
            "--skip-app-discovery"
        ])
        #expect(jsonOut.exitCode == 1, "Expected exit 1 for unreachable proxy; stdout=\(jsonOut.stdout) stderr=\(jsonOut.stderr)")
        let jsonData = try #require(jsonOut.stdout.data(using: .utf8))
        let jsonObj = try #require(try JSONSerialization.jsonObject(with: jsonData) as? [String: Any])
        #expect(jsonObj["app"] as? String == "Himalaya")
        #expect(jsonObj["verdict"] as? String == "blocked")
        #expect(jsonObj["passed"] as? Bool == false)
        #expect(jsonObj["blockReason"] as? String == "unreachable")

        let probes = try #require(jsonObj["probes"] as? [[String: Any]])
        #expect(probes.count == 5)
        #expect(probes[0]["name"] as? String == "localProxyHandshake")
        #expect(probes[0]["severity"] as? String == "fail")
        #expect(probes[1]["name"] as? String == "egressGeo")
        #expect(probes[1]["severity"] as? String == "skipped")
        #expect(probes[2]["name"] as? String == "upstreamTLS")
        #expect(probes[2]["severity"] as? String == "skipped")
        #expect(probes[3]["name"] as? String == "dnsAndProtocolPolicy")
        #expect(probes[3]["severity"] as? String == "pass")
        #expect(probes[4]["name"] as? String == "singleInstance")
        #expect(probes[4]["severity"] as? String == "pass")

        // Ensure zero host user path leakage in output
        let hostUserPrefix = "/" + "Users" + "/"
        #expect(!jsonOut.stdout.contains(hostUserPrefix))

        // 2. Plain-text mode -> exit 1, structured ASCII report, zero Emoji
        let textOut = try await Self.runCLI([
            "--cli-doctor",
            "--app-support-dir", tempDir.path,
            "--skip-app-discovery"
        ])
        #expect(textOut.exitCode == 1)
        #expect(textOut.stdout.contains("Himalaya Doctor - BLOCKED"))
        #expect(textOut.stdout.contains("[FAIL] localProxyHandshake:"))
        #expect(textOut.stdout.contains("[SKIP] egressGeo:"))
        #expect(textOut.stdout.contains("[PASS] singleInstance:"))

        // 3. Invalid arguments -> exit 2
        let badArgOut = try await Self.runCLI(["--cli-doctor", "--unknown-flag"])
        #expect(badArgOut.exitCode == 2)

        // 4. Zero disk log pollution
        #expect(!FileManager.default.fileExists(atPath: paths.appLogURL.path))
    }

    // MARK: - --cli-usage

    @Test("--cli-usage aggregates hermetic usage roots across ranges with zero disk side effects")
    func cliUsageHermeticAggregationAndRanges() async throws {
        let tempSupportDir = try Self.makeTempDir(prefix: "himalaya-cli-usage-support")
        let tempUsageRoot = try Self.makeTempDir(prefix: "himalaya-cli-usage-root")
        defer {
            try? FileManager.default.removeItem(at: tempSupportDir)
            try? FileManager.default.removeItem(at: tempUsageRoot)
        }

        let logsDir = tempUsageRoot.appendingPathComponent("brain/conv-cli-e2e/.system_generated/logs", isDirectory: true)
        try FileManager.default.createDirectory(at: logsDir, withIntermediateDirectories: true)

        let isoFormatter = ISO8601DateFormatter()
        let now = Date()
        let ts1 = isoFormatter.string(from: now.addingTimeInterval(-3_600))        // 1h ago (inside 24h)
        let ts2 = isoFormatter.string(from: now.addingTimeInterval(-7_200))        // 2h ago (inside 24h)
        let ts3 = isoFormatter.string(from: now.addingTimeInterval(-10 * 86_400))  // 10d ago (outside 24h/7d, inside 14d/30d/all)

        let transcriptLines = [
            #"{"step_index":1,"type":"PLANNER_RESPONSE","status":"DONE","created_at":"\#(ts1)","model":"claude-sonnet-4-6","input_tokens":10000,"output_tokens":2000,"cache_read_tokens":40000}"#,
            #"{"step_index":2,"type":"PLANNER_RESPONSE","status":"DONE","created_at":"\#(ts2)","model":"gemini-4-neon","input_tokens":5000,"output_tokens":1000,"cache_read_tokens":15000}"#,
            #"{"step_index":3,"type":"PLANNER_RESPONSE","status":"DONE","created_at":"\#(ts3)","model":"gemini-3.8-flash","input_tokens":8000,"output_tokens":1500,"cache_read_tokens":20000}"#
        ]
        let transcriptURL = logsDir.appendingPathComponent("transcript.jsonl", isDirectory: false)
        try Data((transcriptLines.joined(separator: "\n") + "\n").utf8).write(to: transcriptURL)

        // 1. 24h range includes only steps 1 & 2
        let out24h = try await Self.runCLI([
            "--cli-usage",
            "--range", "24h",
            "--app-support-dir", tempSupportDir.path,
            "--usage-roots", tempUsageRoot.path
        ])
        #expect(out24h.exitCode == 0, "stderr: \(out24h.stderr)")
        let data24h = try #require(out24h.stdout.data(using: .utf8))
        let json24h = try #require(try JSONSerialization.jsonObject(with: data24h) as? [String: Any])
        #expect(json24h["range"] as? String == "24h")
        #expect(json24h["totalRequests"] as? Int == 2)
        #expect(json24h["pricedRequests"] as? Int == 2)
        #expect(json24h["inputTokens"] as? Int == 15_000)
        #expect(json24h["outputTokens"] as? Int == 3_000)
        #expect(json24h["cacheReadTokens"] as? Int == 55_000)
        #expect(json24h["totalTokens"] as? Int == 73_000)
        let hitRate24h = try #require(json24h["cacheHitRate"] as? Double)
        #expect(hitRate24h > 0.7 && hitRate24h < 0.85)
        let cost24h = try #require(json24h["totalCostUSD"] as? Double)
        #expect(cost24h > 0.0)
        let topModels24h = try #require(json24h["topModels"] as? [[String: Any]])
        #expect(topModels24h.count == 2)

        // 2. 14d range includes all 3 steps
        let out14d = try await Self.runCLI([
            "--cli-usage",
            "--range=14d",
            "--app-support-dir", tempSupportDir.path,
            "--usage-roots=\(tempUsageRoot.path)"
        ])
        #expect(out14d.exitCode == 0, "stderr: \(out14d.stderr)")
        let data14d = try #require(out14d.stdout.data(using: .utf8))
        let json14d = try #require(try JSONSerialization.jsonObject(with: data14d) as? [String: Any])
        #expect(json14d["range"] as? String == "14d")
        #expect(json14d["totalRequests"] as? Int == 3)
        #expect(json14d["pricedRequests"] as? Int == 3)
        let topModels14d = try #require(json14d["topModels"] as? [[String: Any]])
        #expect(topModels14d.count == 3)

        // 3. Empty usage root returns valid zero-count JSON
        let emptyRoot = try Self.makeTempDir(prefix: "himalaya-cli-usage-empty")
        defer { try? FileManager.default.removeItem(at: emptyRoot) }
        let outEmpty = try await Self.runCLI([
            "--cli-usage",
            "--range", "all",
            "--app-support-dir", tempSupportDir.path,
            "--usage-roots", emptyRoot.path
        ])
        #expect(outEmpty.exitCode == 0, "stderr: \(outEmpty.stderr)")
        let emptyData = try #require(outEmpty.stdout.data(using: .utf8))
        let emptyObj = try #require(try JSONSerialization.jsonObject(with: emptyData) as? [String: Any])
        #expect(emptyObj["totalRequests"] as? Int == 0)
        #expect(emptyObj["totalTokens"] as? Int == 0)
        #expect((emptyObj["topModels"] as? [[String: Any]])?.isEmpty == true)

        // 4. Invalid --range exits 2
        let badRangeOut = try await Self.runCLI(["--cli-usage", "--range", "99d", "--usage-roots", emptyRoot.path])
        #expect(badRangeOut.exitCode == 2)

        // 5. Zero disk side effects (no himalaya.log, no usage-cache.sqlite)
        let supportPaths = AppSupportPaths(rootURL: tempSupportDir)
        #expect(!FileManager.default.fileExists(atPath: supportPaths.appLogURL.path))
        let usageCacheURL = AntigravityUsageCollector.defaultCacheFileURL(paths: supportPaths)
        #expect(!FileManager.default.fileExists(atPath: usageCacheURL.path))
    }
}
