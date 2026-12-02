import CFNetwork
import Darwin
import Foundation
import os
import Testing
import HimalayaCore
import HimalayaInfra

/// Minimal ephemeral TCP mock server for deterministic proxy probe contract tests.
final class EphemeralMockServer: @unchecked Sendable {
    enum Behavior: Sendable {
        case socks5NoAuth
        case socks5AuthRequired
        case httpOnly
        case immediateClose
    }

    private struct LifecycleState: Sendable {
        var listenFD: Int32?
    }

    let port: Int
    private let lifecycleLock: OSAllocatedUnfairLock<LifecycleState>
    private let behavior: Behavior

    init(behavior: Behavior) throws {
        self.behavior = behavior
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw NSError(domain: "MockServer", code: 1) }
        var one: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))

        var sin = sockaddr_in()
        sin.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        sin.sin_family = sa_family_t(AF_INET)
        sin.sin_port = 0
        sin.sin_addr.s_addr = inet_addr("127.0.0.1")

        let bindRC = withUnsafePointer(to: &sin) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRC == 0, listen(fd, 64) == 0 else {
            _ = close(fd)
            throw NSError(domain: "MockServer", code: 2)
        }

        var bound = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &bound) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                getsockname(fd, sa, &len)
            }
        }

        self.lifecycleLock = OSAllocatedUnfairLock(initialState: LifecycleState(listenFD: fd))
        self.port = Int(UInt16(bigEndian: bound.sin_port))
        startAcceptLoop()
    }

    private func activeListenFD() -> Int32? {
        lifecycleLock.withLock { $0.listenFD }
    }

    private func startAcceptLoop() {
        let ready = DispatchSemaphore(value: 0)
        let acceptThread = Thread { [weak self] in
            ready.signal()
            guard let self else { return }
            while let fd = self.activeListenFD() {
                let client = accept(fd, nil, nil)
                if client < 0 {
                    if errno == EINTR && self.activeListenFD() != nil {
                        continue
                    }
                    break
                }
                let clientThread = Thread { [weak self] in
                    guard let self else {
                        _ = close(client)
                        return
                    }
                    self.handle(client: client)
                }
                clientThread.qualityOfService = .userInitiated
                clientThread.name = "dev.himalaya.test.mockserver.client"
                clientThread.start()
            }
        }
        acceptThread.qualityOfService = .userInitiated
        acceptThread.name = "dev.himalaya.test.mockserver.accept"
        acceptThread.start()
        ready.wait()
    }

    private func handle(client: Int32) {
        defer { _ = close(client) }
        var noSigPipe: Int32 = 1
        _ = setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        var buf = [UInt8](repeating: 0, count: 64)
        let n = recv(client, &buf, buf.count, 0)
        guard n > 0 else { return }

        switch behavior {
        case .socks5NoAuth:
            let rep: [UInt8] = [0x05, 0x00]
            _ = rep.withUnsafeBytes { send(client, $0.baseAddress!, 2, 0) }
        case .socks5AuthRequired:
            let rep: [UInt8] = [0x05, 0x02]
            _ = rep.withUnsafeBytes { send(client, $0.baseAddress!, 2, 0) }
        case .httpOnly:
            let rep = Array("HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\n\r\n".utf8)
            _ = rep.withUnsafeBytes { send(client, $0.baseAddress!, rep.count, 0) }
        case .immediateClose:
            break
        }
    }

    func stop() {
        let fdToClose: Int32? = lifecycleLock.withLock { state in
            let fd = state.listenFD
            state.listenFD = nil
            return fd
        }
        if let fd = fdToClose {
            _ = shutdown(fd, SHUT_RDWR)
            _ = close(fd)
        }
    }

    deinit {
        stop()
    }
}

@Suite("Infrastructure Isolated Contract Tests (18+ contracts)")
struct InfraContractTests {

    private func makeTempDir(_ label: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("himalaya-infra-\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test("01. AtomicFileStore writes 0600 permissions atomically")
    func atomicWritePermissions() throws {
        let dir = try makeTempDir("perm")
        defer { try? FileManager.default.removeItem(at: dir) }
        let target = dir.appendingPathComponent("secret.json")

        try AtomicFileStore.writeAtomically(Data("{\"ok\":true}".utf8), to: target, permissions: 0o600)
        var st = stat()
        #expect(lstat(target.path, &st) == 0)
        #expect((st.st_mode & 0o777) == 0o600)
        let readBack = try AtomicFileStore.readData(at: target)
        #expect(String(data: readBack, encoding: .utf8) == "{\"ok\":true}")
    }

    @Test("02. AtomicFileStore rejects symlink on write (O_NOFOLLOW)")
    func atomicWriteRejectsSymlink() throws {
        let dir = try makeTempDir("symlink-w")
        defer { try? FileManager.default.removeItem(at: dir) }
        let real = dir.appendingPathComponent("real.txt")
        let link = dir.appendingPathComponent("link.txt")
        try Data("orig".utf8).write(to: real)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)

        #expect(throws: AtomicFileStoreError.self) {
            try AtomicFileStore.writeAtomically(Data("pwn".utf8), to: link)
        }
        #expect(try String(contentsOf: real, encoding: .utf8) == "orig")
    }

    @Test("03. AtomicFileStore rejects symlink on read (O_NOFOLLOW)")
    func atomicReadRejectsSymlink() throws {
        let dir = try makeTempDir("symlink-r")
        defer { try? FileManager.default.removeItem(at: dir) }
        let real = dir.appendingPathComponent("real.txt")
        let link = dir.appendingPathComponent("link.txt")
        try Data("secret".utf8).write(to: real)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)

        #expect(throws: AtomicFileStoreError.self) {
            _ = try AtomicFileStore.readData(at: link)
        }
    }

    @Test("04. FIFOPersistenceQueue preserves strict write ordering")
    func fifoQueueOrdering() async throws {
        let dir = try makeTempDir("fifo")
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("seq.txt")
        let queue = FIFOPersistenceQueue(label: "test.fifo")

        for i in 1...50 {
            queue.enqueue {
                try? AtomicFileStore.writeAtomically(Data("\(i)".utf8), to: file)
            }
        }
        await queue.flush()
        let final = try String(data: AtomicFileStore.readData(at: file), encoding: .utf8)
        #expect(final == "50")
    }

    @Test("05. AppSupportPaths isolated root never enters system LaunchAgents scope")
    func isolatedPathsSafety() throws {
        let dir = try makeTempDir("paths")
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = AppSupportPaths(rootURL: dir)
        #expect(paths.isSystemLaunchAgentsScope == false)
        try paths.ensureBaseDirectories()
        #expect(FileManager.default.fileExists(atPath: paths.singBoxBinDirectoryURL.path))
        #expect(FileManager.default.fileExists(atPath: paths.logsDirectoryURL.path))
    }

    @Test("06. ProxyHealthProbe succeeds against live SOCKS5 mock server")
    func healthProbeSocks5OK() async throws {
        let srv = try EphemeralMockServer(behavior: .socks5NoAuth)
        defer { srv.stop() }
        var cfg = ProxyConfig(portMode: .mixed, host: "127.0.0.1", mixedPort: srv.port, socksPort: srv.port, httpPort: srv.port, httpsPort: srv.port)
        cfg.sourceMode = .external
        let report = await ProxyHealthProbe.probe(config: cfg, timeoutMs: 800)
        #expect(report.isHealthy)
        #expect(report.socksReachable)
        #expect(!report.httpOnlyDetected)
        #expect(report.latencyMs != nil)
    }

    @Test("07. ProxyHealthProbe detects HTTP-only port")
    func healthProbeDetectsHTTPOnly() async throws {
        let srv = try EphemeralMockServer(behavior: .httpOnly)
        defer { srv.stop() }
        let cfg = ProxyConfig(portMode: .mixed, host: "127.0.0.1", mixedPort: srv.port, socksPort: srv.port, httpPort: srv.port, httpsPort: srv.port)
        let report = await ProxyHealthProbe.probe(config: cfg, timeoutMs: 800)
        #expect(!report.isHealthy)
        #expect(report.httpOnlyDetected)
    }

    @Test("08. ProxyHealthProbe detects SOCKS5 auth-required")
    func healthProbeDetectsAuthRequired() async throws {
        let srv = try EphemeralMockServer(behavior: .socks5AuthRequired)
        defer { srv.stop() }
        let cfg = ProxyConfig(portMode: .mixed, host: "127.0.0.1", mixedPort: srv.port, socksPort: srv.port, httpPort: srv.port, httpsPort: srv.port)
        let report = await ProxyHealthProbe.probe(config: cfg, timeoutMs: 800)
        #expect(!report.isHealthy)
        #expect(report.authRequired)
    }

    @Test("09. ProxyHealthProbe reports unreachable on dead port")
    func healthProbeDeadPort() async {
        let cfg = ProxyConfig(portMode: .mixed, host: "127.0.0.1", mixedPort: 65432, socksPort: 65432, httpPort: 65432, httpsPort: 65432)
        let report = await ProxyHealthProbe.probe(config: cfg, timeoutMs: 300)
        #expect(!report.isHealthy)
        #expect(!report.socksReachable)
    }

    @Test("10. ProxyAutoDetector scans multiple ports concurrently, filters dead ports, and returns mock SOCKS5 sorted by port")
    func autoDetectorFastScan() async throws {
        let srvA = try EphemeralMockServer(behavior: .socks5NoAuth)
        defer { srvA.stop() }
        let srvB = try EphemeralMockServer(behavior: .socks5NoAuth)
        defer { srvB.stop() }
        let lowPort = min(srvA.port, srvB.port)
        let highPort = max(srvA.port, srvB.port)
        let deadPorts = [65430, 65431, 65433, 65434].filter { $0 != lowPort && $0 != highPort }
        let specs = [
            ProxyAutoDetector.ProbeSpec(preset: .singBox, portMode: .mixed, socksPort: highPort, httpPort: highPort, httpsPort: highPort),
            ProxyAutoDetector.ProbeSpec(preset: .mihomo, portMode: .mixed, socksPort: deadPorts[0], httpPort: deadPorts[0], httpsPort: deadPorts[0]),
            ProxyAutoDetector.ProbeSpec(preset: .clashVerge, portMode: .mixed, socksPort: lowPort, httpPort: lowPort, httpsPort: lowPort),
            ProxyAutoDetector.ProbeSpec(preset: .surge, portMode: .mixed, socksPort: deadPorts[1], httpPort: deadPorts[1], httpsPort: deadPorts[1])
        ]
        let t0 = CFAbsoluteTimeGetCurrent()
        let found = await ProxyAutoDetector.scan(specs: specs, timeoutMs: 800)
        let elapsedMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
        #expect(found.count == 2)
        #expect(found.map(\.socksPort) == [lowPort, highPort])
        #expect(found.map(\.preset) == [.clashVerge, .singBox])
        // Generous upper bound absorbs 3-vCPU CI cooperative pool contention while still guarding against hangs.
        #expect(elapsedMs < 10_000.0)
    }

    @Test("11. SystemProxyReader parses mixed, split, HTTP-only, and disabled settings")
    func systemProxyReaderParsing() {
        let mixedDict: NSDictionary = [
            kCFNetworkProxiesSOCKSEnable as String: 1,
            kCFNetworkProxiesSOCKSProxy as String: "127.0.0.1",
            kCFNetworkProxiesSOCKSPort as String: 2081,
            kCFNetworkProxiesHTTPEnable as String: 1,
            kCFNetworkProxiesHTTPProxy as String: "127.0.0.1",
            kCFNetworkProxiesHTTPPort as String: 2081
        ]
        let mixed = SystemProxyReader.parse(settings: mixedDict)
        #expect(mixed?.portMode == .mixed)
        #expect(mixed?.socksPort == 2081)

        let splitDict: NSDictionary = [
            kCFNetworkProxiesSOCKSEnable as String: 1,
            kCFNetworkProxiesSOCKSProxy as String: "127.0.0.1",
            kCFNetworkProxiesSOCKSPort as String: 6153,
            kCFNetworkProxiesHTTPEnable as String: 1,
            kCFNetworkProxiesHTTPProxy as String: "127.0.0.1",
            kCFNetworkProxiesHTTPPort as String: 6152
        ]
        let split = SystemProxyReader.parse(settings: splitDict)
        #expect(split?.portMode == .split)
        #expect(split?.socksPort == 6153)
        #expect(split?.httpPort == 6152)

        let httpOnlyDict: NSDictionary = [
            kCFNetworkProxiesHTTPEnable as String: 1,
            kCFNetworkProxiesHTTPProxy as String: "127.0.0.1",
            kCFNetworkProxiesHTTPPort as String: 8080
        ]
        let httpOnly = SystemProxyReader.parse(settings: httpOnlyDict)
        #expect(httpOnly?.isHTTPOnly == true)

        #expect(SystemProxyReader.parse(settings: [:]) == nil)
    }

    @Test("12. ManagedSingBoxController public IPv4 filter excludes private/CGNAT/FakeIP")
    func publicIPv4Filter() {
        #expect(ManagedSingBoxController.isPublicIPv4(NoProxyMatcher.parseIPv4("1.1.1.1")!))
        #expect(ManagedSingBoxController.isPublicIPv4(NoProxyMatcher.parseIPv4("8.8.8.8")!))
        #expect(!ManagedSingBoxController.isPublicIPv4(NoProxyMatcher.parseIPv4("127.0.0.1")!))
        #expect(!ManagedSingBoxController.isPublicIPv4(NoProxyMatcher.parseIPv4("10.0.0.1")!))
        #expect(!ManagedSingBoxController.isPublicIPv4(NoProxyMatcher.parseIPv4("172.16.5.1")!))
        #expect(!ManagedSingBoxController.isPublicIPv4(NoProxyMatcher.parseIPv4("192.168.1.1")!))
        #expect(!ManagedSingBoxController.isPublicIPv4(NoProxyMatcher.parseIPv4("100.64.1.1")!))
        #expect(!ManagedSingBoxController.isPublicIPv4(NoProxyMatcher.parseIPv4("198.18.0.5")!))
    }

    @Test("13. ManagedSingBoxController LaunchAgent plist uses 0600, Umask=63, RunAtLoad & KeepAlive")
    func launchAgentPlistContract() async throws {
        let dir = try makeTempDir("launchagent")
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = AppSupportPaths(rootURL: dir)
        let ctrl = ManagedSingBoxController(paths: paths)

        try await ctrl.setAutoStartOnLogin(true)
        let plistURL = paths.singBoxLaunchAgentPlistURL
        #expect(FileManager.default.fileExists(atPath: plistURL.path))

        var st = stat()
        #expect(lstat(plistURL.path, &st) == 0)
        #expect((st.st_mode & 0o777) == 0o600)

        let data = try AtomicFileStore.readData(at: plistURL)
        let dict = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        #expect(dict?["Label"] as? String == AppSupportPaths.singBoxLaunchAgentLabel)
        #expect(dict?["Umask"] as? Int == 63)
        #expect(dict?["RunAtLoad"] as? Bool == true)
        let keepAlive = dict?["KeepAlive"] as? [String: Any]
        #expect(keepAlive?["SuccessfulExit"] as? Bool == false)

        try await ctrl.setAutoStartOnLogin(false)
        #expect(!FileManager.default.fileExists(atPath: plistURL.path))
    }

    @Test("14. ManagedSingBoxController config check promotes good config & preserves last-good on failure")
    func singBoxConfigCheckAndPreservation() async throws {
        let dir = try makeTempDir("sb-check")
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = AppSupportPaths(rootURL: dir)
        try paths.ensureBaseDirectories()

        // Install a mock sing-box script that succeeds on valid JSON without "REJECT_ME"
        let mockScript = """
        #!/bin/sh
        if [ "$1" = "version" ]; then
            echo "sing-box version 1.14.0"
            exit 0
        fi
        if [ "$1" = "check" ]; then
            if grep -q "REJECT_ME" "$3"; then
                echo "simulated syntax failure" >&2
                exit 1
            fi
            exit 0
        fi
        exit 0
        """
        try AtomicFileStore.writeAtomically(Data(mockScript.utf8), to: paths.singBoxBinaryURL, permissions: 0o755)

        let ctrl = ManagedSingBoxController(paths: paths)
        let nodes = SingBoxSubscriptionParser.parse("anytls://pw@1.1.1.1:443#N1")
        let goodProfile = SingBoxProfileConfig(listenPort: 2081, parsedNodes: nodes)

        let firstJSON = try await ctrl.compileValidateAndInstallConfig(profile: goodProfile)
        #expect(firstJSON.contains("N1"))
        #expect(await ctrl.readCurrentConfigText() == firstJSON)

        // Second compilation fails check -> original config.json MUST remain untouched!
        var badProfile = goodProfile
        badProfile.customTemplateJSON = "{\"inbounds\":[],\"outbounds\":[\"REJECT_ME\",\"{{SUBSCRIPTION_OUTBOUNDS}}\"]}"
        await #expect(throws: ManagedSingBoxError.self) {
            _ = try await ctrl.compileValidateAndInstallConfig(profile: badProfile)
        }
        #expect(await ctrl.readCurrentConfigText() == firstJSON)
    }

    @Test("15. ManagedSingBoxController zero-restart log rotation keeps tail in .log.1 and truncates active log")
    func logRotationContract() async throws {
        let dir = try makeTempDir("logrot")
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = AppSupportPaths(rootURL: dir)
        try paths.ensureBaseDirectories()

        let ctrl = ManagedSingBoxController(paths: paths, logMaxBytes: 1024, logRetainBytes: 256)
        let payload = String(repeating: "A", count: 1500) + String(repeating: "Z", count: 256)
        try AtomicFileStore.writeAtomically(Data(payload.utf8), to: paths.singBoxLogURL, permissions: 0o600)

        try await ctrl.rotateLogIfNeeded()

        let active = try AtomicFileStore.readData(at: paths.singBoxLogURL)
        let rotated = try AtomicFileStore.readData(at: paths.singBoxRotatedLogURL)
        #expect(active.count == 0)
        #expect(rotated.count == 256)
        #expect(String(data: rotated, encoding: .utf8) == String(repeating: "Z", count: 256))
    }

    @Test("16. ManagedSingBoxController read-only local binary import never modifies original")
    func localBinaryImportContract() async throws {
        let dir = try makeTempDir("import-bin")
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = AppSupportPaths(rootURL: dir.appendingPathComponent("app-support", isDirectory: true))
        let externalBin = dir.appendingPathComponent("external-sing-box")
        let script = "#!/bin/sh\necho 'sing-box version 1.13.8'\n"
        try AtomicFileStore.writeAtomically(Data(script.utf8), to: externalBin, permissions: 0o755)

        let ctrl = ManagedSingBoxController(paths: paths, localCandidatePaths: [externalBin.path])
        let version = try await ctrl.importLocalBinary()
        #expect(version == SingBoxVersion(major: 1, minor: 13, patch: 8))
        #expect(FileManager.default.fileExists(atPath: externalBin.path))
        #expect(FileManager.default.isExecutableFile(atPath: paths.singBoxBinaryURL.path))
    }

    @Test("17. AppDiscovery discovers valid .app bundles in custom directories")
    func appDiscoveryContract() throws {
        let dir = try makeTempDir("discover")
        defer { try? FileManager.default.removeItem(at: dir) }
        let mockApp = dir.appendingPathComponent("Antigravity.app", isDirectory: true)
        let contents = mockApp.appendingPathComponent("Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        let plist = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0"><dict>
            <key>CFBundleName</key><string>Antigravity</string>
            <key>CFBundleIdentifier</key><string>com.google.antigravity.mock</string>
            <key>CFBundleShortVersionString</key><string>1.2.3</string>
        </dict></plist>
        """
        try Data(plist.utf8).write(to: contents.appendingPathComponent("Info.plist"))

        let found = AppDiscovery.discoverAntigravityApps(in: [dir])
        #expect(found.count == 1)
        #expect(found[0].bundleIdentifier == "com.google.antigravity.mock")
        #expect(found[0].version == "1.2.3")
    }

    @Test("18. ProxyEngineStrategy builds isolated hot proxy.env & direct Chromium flags")
    func engineStrategiesContract() throws {
        let dir = try makeTempDir("engine")
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = AppSupportPaths(rootURL: dir)

        let fakeApp = dir.appendingPathComponent("Fake.app", isDirectory: true)
        let macOSDir = fakeApp.appendingPathComponent("Contents/MacOS", isDirectory: true)
        try FileManager.default.createDirectory(at: macOSDir, withIntermediateDirectories: true)
        try Data("#!/bin/sh\n".utf8).write(to: macOSDir.appendingPathComponent("Fake"))
        let plist = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0"><dict>
            <key>CFBundleExecutable</key><string>Fake</string>
        </dict></plist>
        """
        try Data(plist.utf8).write(to: fakeApp.appendingPathComponent("Contents/Info.plist"))

        var cfg = ProxyConfig(host: "127.0.0.1", mixedPort: 7890, socksPort: 7890, httpPort: 7890, httpsPort: 7890, blockUDP: true)
        let isoPlan = try IsolatedCopyEngine().prepareLaunchPlan(sourceAppURL: fakeApp, runtimeAppURL: fakeApp, config: cfg, paths: paths)
        #expect(isoPlan.environment["HIMALAYA_ENV_FILE"] == paths.proxyEnvURL.path)
        let envText = try String(data: AtomicFileStore.readData(at: paths.proxyEnvURL), encoding: .utf8) ?? ""
        #expect(envText.contains("HIMALAYA_PROXY_PORT=7890"))

        let directPlanUDPOn = try DirectOriginalEngine().prepareLaunchPlan(sourceAppURL: fakeApp, runtimeAppURL: fakeApp, config: cfg, paths: paths)
        #expect(directPlanUDPOn.arguments.contains("--disable-quic"))
        #expect(directPlanUDPOn.arguments.contains("--proxy-server=socks5://127.0.0.1:7890"))

        cfg.blockUDP = false
        let directPlanUDPOff = try DirectOriginalEngine().prepareLaunchPlan(sourceAppURL: fakeApp, runtimeAppURL: fakeApp, config: cfg, paths: paths)
        #expect(!directPlanUDPOff.arguments.contains("--disable-quic"))
    }

    @Test("19. Real sing-box binary validates failClosed2081 & smartRouting2081 across all 6 protocols with dns-remote DoH")
    func realSingBoxCheckContract() async throws {
        let fm = FileManager.default
        let candidatePaths = [
            "/opt/homebrew/bin/sing-box",
            "/usr/local/bin/sing-box"
        ]
        let binaryURL: URL? = candidatePaths
            .first(where: { fm.isExecutableFile(atPath: $0) })
            .map { URL(fileURLWithPath: $0) }
            ?? {
                let which = AsyncProcessRunner.runSync(
                    executable: URL(fileURLWithPath: "/usr/bin/which"),
                    arguments: ["sing-box"],
                    timeout: .seconds(5)
                )
                let path = which.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
                return (which.exitCode == 0 && !path.isEmpty && fm.isExecutableFile(atPath: path))
                    ? URL(fileURLWithPath: path)
                    : nil
            }()

        guard let binaryURL else {
            return
        }

        let dir = try makeTempDir("real-singbox-check")
        defer { try? fm.removeItem(at: dir) }

        let versionOut = await AsyncProcessRunner.run(
            executable: binaryURL,
            arguments: ["version"],
            timeout: .seconds(5)
        )
        #expect(versionOut.exitCode == 0)
        let version = SingBoxVersion.parse(from: versionOut.stdout + "\n" + versionOut.stderr) ?? .v1_13

        let rawSubscription = """
        anytls://anytlspass@anytls.example.com:443?sni=anytls.example.com&fp=chrome#AnyTLS-Node
        vless://11111111-2222-3333-4444-555555555555@vless.example.com:443?security=reality&flow=xtls-rprx-vision&pbk=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA&sid=abcd&sni=cdn.example.com&fp=chrome#VLESS-Reality
        hysteria2://hy2pass@hy2.example.com:8443?sni=hy2.example.com&mport=20000-30000&obfs=salamander&obfs-password=obfpass&pinSHA256=sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef#Hy2-Full
        trojan://trojanpass@trojan.example.com:443?sni=trojan.example.com&fp=chrome#Trojan-Node
        ss://YWVzLTI1Ni1nY206c3NwYXNz@ss.example.com:8388#SS-Node
        tuic://11111111-2222-3333-4444-555555555555:tuicpass@tuic.example.com:8443?sni=tuic.example.com&congestion_control=bbr&alpn=h3#TUIC-Node
        """

        let nodes = SingBoxSubscriptionParser.parse(rawSubscription, singBoxVersion: version)
        #expect(nodes.count == 6)

        for mode in [SingBoxRoutingMode.failClosed2081, SingBoxRoutingMode.smartRouting2081] {
            let profile = SingBoxProfileConfig(
                listenPort: 2081,
                routingMode: mode,
                parsedNodes: nodes
            )
            let compiled = try SingBoxTemplateCompiler.compile(
                profile: profile,
                singBoxVersion: version
            )
            #expect(compiled.contains("\"dns-remote\""))
            #expect(!compiled.contains("\"node-hosts\""))

            let cfgURL = dir.appendingPathComponent("config-\(mode.rawValue).json")
            try AtomicFileStore.writeAtomically(Data(compiled.utf8), to: cfgURL, permissions: 0o600)

            let check = await AsyncProcessRunner.run(
                executable: binaryURL,
                arguments: ["check", "-c", cfgURL.path],
                timeout: .seconds(10)
            )
            #expect(
                check.exitCode == 0,
                "sing-box check failed for \(mode.rawValue) (v\(version.displayString)): \(check.stderr)\(check.stdout)"
            )
        }
    }

    @Test("20. AppLogCenter dynamic minimumLevel, 0600 disk persistence, circular overwrite reload & clear")
    func appLogCenterContract() async throws {
        let dir = try makeTempDir("applog")
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = AppSupportPaths(rootURL: dir)

        let center = AppLogCenter(
            paths: paths,
            capacity: 5,
            maxDiskBytes: 2048,
            minimumLevel: .info,
            enableDiskPersistence: true
        )

        let observerCount = OSAllocatedUnfairLock<Int>(initialState: 0)
        let obsID = center.addObserver {
            observerCount.withLock { $0 += 1 }
        }

        // Dynamic minimumLevel filtering
        center.log(.debug, category: .app, source: "UnitTest", "debug-dropped")
        center.log(.info, category: .app, source: "UnitTest", "info-1")
        center.log(.warning, category: .proxy, source: "UnitTest", "warn-2")
        #expect(center.snapshot().entries.map(\.message) == ["info-1", "warn-2"])

        center.minimumLevel = .debug
        center.log(.debug, category: .runtime, source: "UnitTest", "debug-3")
        #expect(center.snapshot().entries.map(\.message) == ["info-1", "warn-2", "debug-3"])

        center.minimumLevel = .error
        center.log(.warning, category: .singBox, source: "UnitTest", "warn-dropped")
        center.log(.error, category: .singBox, source: "UnitTest", "error-4")
        #expect(center.snapshot().entries.map(\.message) == ["info-1", "warn-2", "debug-3", "error-4"])

        await center.flushPersistence()

        // Verify 0600 permissions on himalaya.log
        var st = stat()
        #expect(lstat(paths.appLogURL.path, &st) == 0)
        #expect((st.st_mode & 0o777) == 0o600)

        // Over-capacity circular overwrite (capacity = 5, maxDiskBytes = 2048)
        center.minimumLevel = .debug
        for i in 5...18 {
            center.log(.info, category: .system, source: "Stress", "entry-\(i)-\(String(repeating: "x", count: 24))")
        }
        await center.flushPersistence()

        let snapAfterOverflow = center.snapshot()
        #expect(snapAfterOverflow.entries.count == 5)
        #expect(snapAfterOverflow.evictedCount == 13)
        #expect(snapAfterOverflow.totalWritten == 18)
        #expect(snapAfterOverflow.entries.first?.message.hasPrefix("entry-14-") == true)
        #expect(snapAfterOverflow.entries.last?.message.hasPrefix("entry-18-") == true)

        let diskData = try AtomicFileStore.readData(at: paths.appLogURL)
        #expect(diskData.count <= 2048)
        #expect(lstat(paths.appLogURL.path, &st) == 0)
        #expect((st.st_mode & 0o777) == 0o600)

        // Reload fresh AppLogCenter from disk and verify newest circular entries survived intact
        let reloaded = AppLogCenter(
            paths: paths,
            capacity: 5,
            maxDiskBytes: 2048,
            minimumLevel: .info,
            enableDiskPersistence: true
        )
        let reloadedSnap = reloaded.snapshot()
        #expect(reloadedSnap.entries.count == snapAfterOverflow.entries.count)
        #expect(reloadedSnap.entries.map(\.message) == snapAfterOverflow.entries.map(\.message))
        #expect(reloadedSnap.entries.map(\.id) == snapAfterOverflow.entries.map(\.id))

        let exported = reloaded.exportPlainText(entries: reloadedSnap.entries)
        #expect(exported.contains("[INF] [system] Stress: entry-18-"))

        // Byte-size circular cap verification (small maxDiskBytes forces byte-based eviction below entry capacity)
        let tightCenter = AppLogCenter(
            paths: AppSupportPaths(rootURL: dir.appendingPathComponent("tight", isDirectory: true)),
            capacity: 100,
            maxDiskBytes: 700,
            minimumLevel: .debug,
            enableDiskPersistence: true
        )
        for i in 1...12 {
            tightCenter.log(.info, category: .storage, source: "Tight", "payload-\(i)-\(String(repeating: "z", count: 80))")
        }
        await tightCenter.flushPersistence()
        let tightData = try AtomicFileStore.readData(at: tightCenter.paths.appLogURL)
        #expect(tightData.count <= 700)
        let tightReloaded = AppLogCenter(
            paths: tightCenter.paths,
            capacity: 100,
            maxDiskBytes: 700,
            minimumLevel: .debug,
            enableDiskPersistence: true
        )
        #expect(!tightReloaded.snapshot().entries.isEmpty)
        #expect(tightReloaded.snapshot().entries.last?.message.hasPrefix("payload-12-") == true)

        // Clear empties both memory and disk atomically
        center.removeObserver(obsID)
        let countBeforeClear = observerCount.withLock { $0 }
        #expect(countBeforeClear > 0)

        center.clear()
        await center.flushPersistence()
        #expect(observerCount.withLock { $0 } == countBeforeClear)
        #expect(center.snapshot().entries.isEmpty)
        #expect(center.snapshot().totalWritten == 0)
        #expect(center.snapshot().evictedCount == 0)
        #expect(try AtomicFileStore.readData(at: paths.appLogURL).isEmpty)

        let reloadedAfterClear = AppLogCenter(
            paths: paths,
            capacity: 5,
            maxDiskBytes: 2048,
            minimumLevel: .info,
            enableDiskPersistence: true
        )
        #expect(reloadedAfterClear.snapshot().entries.isEmpty)
    }

    @Test("21. AtomicFileStore rejects FIFO named pipe without hanging, rejects ancestor symlinks, and AppSupportPaths tightens 0700")
    func atomicFileStoreFIFOAndAncestorSymlinkContract() throws {
        let dir = try makeTempDir("fifo-ancestor")
        defer { try? FileManager.default.removeItem(at: dir) }

        // 1. Named pipe (FIFO) MUST be rejected immediately without blocking on O_RDONLY
        let fifoURL = dir.appendingPathComponent("trap.fifo")
        #expect(mkfifo(fifoURL.path, 0o600) == 0)
        let t0 = CFAbsoluteTimeGetCurrent()
        do {
            _ = try AtomicFileStore.readData(at: fifoURL)
            Issue.record("Expected nonRegularFileRejected when reading FIFO")
        } catch let err as AtomicFileStoreError {
            #expect(err == .nonRegularFileRejected(fifoURL.path))
        }
        #expect((CFAbsoluteTimeGetCurrent() - t0) < 0.5)

        // 2. Ancestor directory symlink MUST be rejected on both write and read
        let realDir = dir.appendingPathComponent("real-dir", isDirectory: true)
        let linkDir = dir.appendingPathComponent("link-dir", isDirectory: true)
        try FileManager.default.createDirectory(at: realDir, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: linkDir, withDestinationURL: realDir)

        let existingFile = realDir.appendingPathComponent("secret.txt")
        try Data("keep".utf8).write(to: existingFile)

        let viaSymlinkNested = linkDir.appendingPathComponent("sub/new.txt")
        #expect(throws: AtomicFileStoreError.self) {
            try AtomicFileStore.writeAtomically(Data("bad".utf8), to: viaSymlinkNested)
        }
        let viaSymlinkExisting = linkDir.appendingPathComponent("secret.txt")
        #expect(throws: AtomicFileStoreError.self) {
            _ = try AtomicFileStore.readData(at: viaSymlinkExisting)
        }

        // 3. AppSupportPaths.ensureBaseDirectories tightens pre-existing 0755 directories to 0700
        let rootDir = dir.appendingPathComponent("tighten-root", isDirectory: true)
        try FileManager.default.createDirectory(at: rootDir, withIntermediateDirectories: true)
        #expect(chmod(rootDir.path, 0o755) == 0)

        let paths = AppSupportPaths(rootURL: rootDir)
        try paths.ensureBaseDirectories()

        var st = stat()
        #expect(lstat(paths.rootURL.path, &st) == 0)
        #expect((st.st_mode & 0o777) == 0o700)
        #expect(lstat(paths.logsDirectoryURL.path, &st) == 0)
        #expect((st.st_mode & 0o777) == 0o700)
    }

    @Test("22. AppLogRedactor scrubs credentials/query secrets/Bearer and AppLogCenter.shared disables disk persistence in tests")
    func appLogRedactorAndSharedTestIsolationContract() async throws {
        // Test environment isolation: AppLogCenter.shared MUST NOT write to host himalaya.log
        #expect(AppLogCenter.isNonInteractiveOrTestEnvironment == true)
        #expect(AppLogCenter.shared.enableDiskPersistence == false)

        // URL credentials + query parameters + Bearer token redaction
        let sensitive = "GET https://alice:s3cr3t@sub.example.com/feed?token=tok123&password=pw99&api_key=k_abc&secret=s_xyz&auth=a_777&port=2081 Authorization: Bearer eyJhbGciOiJIUzI1NiJ9.payload.sig"
        let redacted = AppLogRedactor.redact(sensitive)
        #expect(!redacted.contains("alice:s3cr3t"))
        #expect(!redacted.contains("tok123"))
        #expect(!redacted.contains("pw99"))
        #expect(!redacted.contains("k_abc"))
        #expect(!redacted.contains("s_xyz"))
        #expect(!redacted.contains("a_777"))
        #expect(!redacted.contains("eyJhbGciOiJIUzI1NiJ9"))
        #expect(redacted.contains("https://***@sub.example.com/feed"))
        #expect(redacted.contains("token=***"))
        #expect(redacted.contains("password=***"))
        #expect(redacted.contains("api_key=***"))
        #expect(redacted.contains("secret=***"))
        #expect(redacted.contains("auth=***"))
        #expect(redacted.contains("port=2081"))
        #expect(redacted.contains("Bearer ***"))

        let proxyURI = "Imported anytls://my:colon:pass@node.example.com:443?obfs-password=obfsecret#HK"
        let redactedURI = AppLogRedactor.redact(proxyURI)
        #expect(!redactedURI.contains("my:colon:pass"))
        #expect(!redactedURI.contains("obfsecret"))
        #expect(redactedURI.contains("anytls://***@node.example.com:443"))
        #expect(redactedURI.contains("obfs-password=***"))

        let benign = "Connected to 127.0.0.1:2081 (contact ops@example.com)"
        #expect(AppLogRedactor.redact(benign) == benign)

        // AppLogCenter.log applies redaction to both memory and background-encoded JSONL disk persistence
        let dir = try makeTempDir("applog-redact")
        defer { try? FileManager.default.removeItem(at: dir) }
        let center = AppLogCenter(
            paths: AppSupportPaths(rootURL: dir),
            capacity: 10,
            maxDiskBytes: 4096,
            minimumLevel: .debug,
            enableDiskPersistence: true
        )
        center.info(category: .singBox, source: "Sub", "Fetching https://u:p@host.test/s?token=topsecret Bearer xyz987")
        await center.flushPersistence()

        let entry = try #require(center.snapshot().entries.first)
        #expect(!entry.message.contains("u:p"))
        #expect(!entry.message.contains("topsecret"))
        #expect(!entry.message.contains("xyz987"))

        let diskText = String(data: try AtomicFileStore.readData(at: center.paths.appLogURL), encoding: .utf8) ?? ""
        #expect(!diskText.contains("topsecret"))
        #expect(!diskText.contains("xyz987"))
        #expect(diskText.contains("token=***"))
        #expect(diskText.contains("Bearer ***"))
    }

    @Test("23. RuntimeBuilder Mach-O classification, manifest freshness, app-update.yml deletion, stale staging sweep & bundled payload guard")
    func runtimeBuilderManifestAndMachOContract() async throws {
        let dir = try makeTempDir("runtime-manifest")
        defer { try? FileManager.default.removeItem(at: dir) }
        let fm = FileManager.default

        // 1. Packaged .app MUST NEVER fall back to CWD ./build/c
        let emptyResources = dir.appendingPathComponent("empty-res", isDirectory: true)
        try fm.createDirectory(at: emptyResources, withIntermediateDirectories: true)
        let fakeCwd = dir.appendingPathComponent("fake-cwd", isDirectory: true)
        let fakeBuildC = fakeCwd.appendingPathComponent("build/c", isDirectory: true)
        try fm.createDirectory(at: fakeBuildC, withIntermediateDirectories: true)
        try AtomicFileStore.writeAtomically(Data("dylib".utf8), to: fakeBuildC.appendingPathComponent("libhimalaya_proxy.dylib"), permissions: 0o755)
        try AtomicFileStore.writeAtomically(Data("#!/bin/sh\n".utf8), to: fakeBuildC.appendingPathComponent("HimalayaGateLauncher"), permissions: 0o755)

        #expect(
            RuntimePayloads.locateDefault(
                bundlePath: "/Applications/Himalaya.app",
                resourceURL: emptyResources,
                currentDirectoryPath: fakeCwd.path
            ) == nil
        )
        #expect(
            RuntimePayloads.locateDefault(
                bundlePath: "/tmp/himalaya-cli",
                resourceURL: emptyResources,
                currentDirectoryPath: fakeCwd.path
            ) != nil
        )

        // 2. Locate real built C11 payloads from repo root (built by scripts/build_c.sh)
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let buildCDir = repoRoot.appendingPathComponent("build/c", isDirectory: true)
        let dylibURL = buildCDir.appendingPathComponent("libhimalaya_proxy.dylib")
        let launcherURL = buildCDir.appendingPathComponent("HimalayaGateLauncher")
        let testTargetURL = buildCDir.appendingPathComponent("himalaya_test_target")
        guard fm.fileExists(atPath: dylibURL.path),
              fm.isExecutableFile(atPath: launcherURL.path),
              fm.isExecutableFile(atPath: testTargetURL.path)
        else {
            Issue.record("Missing C11 payloads in build/c; run bash scripts/build_c.sh first")
            return
        }

        // Verify Mach-O classifier distinguishes MH_EXECUTE, MH_DYLIB, JS script (+x), and symlinks
        #expect(RuntimeBuilder.classifyMachO(at: launcherURL) == .execute)
        #expect(RuntimeBuilder.classifyMachO(at: testTargetURL) == .execute)
        #expect(RuntimeBuilder.classifyMachO(at: dylibURL) == .dylibOrBundle)

        let jsScript = dir.appendingPathComponent("chrome-devtools.js")
        try AtomicFileStore.writeAtomically(Data("#!/usr/bin/env node\nconsole.log('ok');\n".utf8), to: jsScript, permissions: 0o755)
        #expect(RuntimeBuilder.classifyMachO(at: jsScript) == .nonMachO)

        let symExec = dir.appendingPathComponent("symlink-exec")
        try fm.createSymbolicLink(at: symExec, withDestinationURL: launcherURL)
        #expect(RuntimeBuilder.classifyMachO(at: symExec) == .nonMachO)

        // 3. Build an isolated mock .app with Resources/app-update.yml + Resources/bin/* (exec + js)
        let sourceApp = dir.appendingPathComponent("MockTarget.app", isDirectory: true)
        let macOSDir = sourceApp.appendingPathComponent("Contents/MacOS", isDirectory: true)
        let resourcesBinDir = sourceApp.appendingPathComponent("Contents/Resources/bin", isDirectory: true)
        try fm.createDirectory(at: macOSDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: resourcesBinDir, withIntermediateDirectories: true)

        let sourceExec = macOSDir.appendingPathComponent("MockTarget")
        try fm.copyItem(at: testTargetURL, to: sourceExec)
        try fm.copyItem(at: testTargetURL, to: resourcesBinDir.appendingPathComponent("helper-bin"))
        try fm.copyItem(at: jsScript, to: resourcesBinDir.appendingPathComponent("chrome-devtools.js"))
        try Data("provider: generic\nurl: https://example.com\n".utf8)
            .write(to: sourceApp.appendingPathComponent("Contents/Resources/app-update.yml"))

        let infoPlist = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0"><dict>
            <key>CFBundleExecutable</key><string>MockTarget</string>
            <key>CFBundleIdentifier</key><string>dev.himalaya.mock.runtime</string>
            <key>CFBundleName</key><string>MockTarget</string>
            <key>CFBundlePackageType</key><string>APPL</string>
            <key>CFBundleShortVersionString</key><string>1.2.3</string>
            <key>CFBundleVersion</key><string>42</string>
        </dict></plist>
        """
        try Data(infoPlist.utf8).write(to: sourceApp.appendingPathComponent("Contents/Info.plist"))

        let supportPaths = AppSupportPaths(rootURL: dir.appendingPathComponent("support", isDirectory: true))
        try supportPaths.ensureBaseDirectories()

        // Plant a stale .staging-* orphan directory to confirm prepareStaging sweeps it
        let staleStaging = supportPaths.runtimeDirectoryURL.appendingPathComponent(".staging-orphan-old", isDirectory: true)
        try fm.createDirectory(at: staleStaging, withIntermediateDirectories: true)

        let builder = RuntimeBuilder(paths: supportPaths)
        let payloads = RuntimePayloads(interposeDylibURL: dylibURL, gateLauncherURL: launcherURL)
        let runtimeApp = try await builder.buildIsolatedCopyAsync(sourceAppURL: sourceApp, payloads: payloads)

        // Stale staging swept
        #expect(!fm.fileExists(atPath: staleStaging.path))
        // app-update.yml completely deleted (not 0-byte)
        #expect(!fm.fileExists(atPath: runtimeApp.appendingPathComponent("Contents/Resources/app-update.yml").path))
        // JS script untouched
        let copiedJS = try String(contentsOf: runtimeApp.appendingPathComponent("Contents/Resources/bin/chrome-devtools.js"), encoding: .utf8)
        #expect(copiedJS.contains("console.log('ok')"))

        // Manifest written with schemaVersion == 3, hostAppVersion & payloadsDigest
        let manifestURL = runtimeApp.appendingPathComponent("Contents/Resources/\(RuntimeBuilder.runtimeManifestFileName)")
        let manifest = try AtomicFileStore.readJSON(RuntimeManifest.self, from: manifestURL)
        let expectedPayloadsDigest = try #require(RuntimeBuilder.computePayloadsDigest(for: payloads))
        #expect(manifest.schemaVersion == RuntimeBuilder.runtimeManifestSchemaVersion)
        #expect(manifest.schemaVersion == 3)
        #expect(manifest.sourceShortVersion == "1.2.3")
        #expect(manifest.sourceBundleVersion == "42")
        #expect(manifest.hostAppVersion == RuntimeBuilder.currentHostAppVersion())
        #expect(manifest.payloadsDigest == expectedPayloadsDigest)
        #expect(manifest.payloadsDigest.count == 64)

        // Real executable bound to original CFBundleIdentifier
        let realExecURL = runtimeApp.appendingPathComponent("Contents/MacOS/MockTarget.real")
        let codesignInfo = await AsyncProcessRunner.run(
            executable: URL(fileURLWithPath: "/usr/bin/codesign"),
            arguments: ["-dvv", realExecURL.path],
            timeout: .seconds(10)
        )
        #expect(codesignInfo.exitCode == 0)
        #expect((codesignInfo.stderr + codesignInfo.stdout).contains("Identifier=dev.himalaya.mock.runtime"))

        // Freshness check returns true while source, hostAppVersion, and payloads are unchanged
        #expect(await builder.isRuntimeUpToDate(sourceAppURL: sourceApp, runtimeAppURL: runtimeApp) == true)
        #expect(await builder.isRuntimeUpToDate(sourceAppURL: sourceApp, runtimeAppURL: runtimeApp, payloads: payloads) == true)

        // Updating hostAppVersion (simulating Himalaya self-update) invalidates freshness check
        #expect(
            await builder.isRuntimeUpToDate(
                sourceAppURL: sourceApp,
                runtimeAppURL: runtimeApp,
                payloads: payloads,
                hostAppVersion: "9.9.9+999"
            ) == false
        )

        // Updating either C11 payload (simulating dylib/launcher update) invalidates freshness check
        let mutatedDylibURL = dir.appendingPathComponent("mutated_libhimalaya_proxy.dylib")
        var mutatedDylibData = try Data(contentsOf: dylibURL)
        mutatedDylibData.append(0x5A)
        try AtomicFileStore.writeAtomically(mutatedDylibData, to: mutatedDylibURL, permissions: 0o755)
        let mutatedDylibPayloads = RuntimePayloads(interposeDylibURL: mutatedDylibURL, gateLauncherURL: launcherURL)
        #expect(RuntimeBuilder.computePayloadsDigest(for: mutatedDylibPayloads) != expectedPayloadsDigest)
        #expect(
            await builder.isRuntimeUpToDate(
                sourceAppURL: sourceApp,
                runtimeAppURL: runtimeApp,
                payloads: mutatedDylibPayloads
            ) == false
        )

        let mutatedLauncherURL = dir.appendingPathComponent("mutated_HimalayaGateLauncher")
        var mutatedLauncherData = try Data(contentsOf: launcherURL)
        mutatedLauncherData.append(0xA5)
        try AtomicFileStore.writeAtomically(mutatedLauncherData, to: mutatedLauncherURL, permissions: 0o755)
        let mutatedLauncherPayloads = RuntimePayloads(interposeDylibURL: dylibURL, gateLauncherURL: mutatedLauncherURL)
        #expect(RuntimeBuilder.computePayloadsDigest(for: mutatedLauncherPayloads) != expectedPayloadsDigest)
        #expect(
            await builder.isRuntimeUpToDate(
                sourceAppURL: sourceApp,
                runtimeAppURL: runtimeApp,
                payloads: mutatedLauncherPayloads
            ) == false
        )

        // Updating source executable mtime invalidates freshness check
        let futureDate = Date().addingTimeInterval(10)
        try fm.setAttributes([.modificationDate: futureDate], ofItemAtPath: sourceExec.path)
        #expect(await builder.isRuntimeUpToDate(sourceAppURL: sourceApp, runtimeAppURL: runtimeApp) == false)
    }

    @Test("24. ManagedSingBoxController enforces HTTPS/loopback, streaming 2MB cap, fail-closed proxy, SHA-256 & exact argv0 matching")
    func singBoxDownloadSecurityAndProcessMatchingContract() async throws {
        // 1. URL scheme validation
        #expect(throws: ManagedSingBoxError.self) {
            _ = try ManagedSingBoxController.validateSubscriptionURL("http://example.com/sub")
        }
        #expect(throws: ManagedSingBoxError.self) {
            _ = try ManagedSingBoxController.validateSubscriptionURL("file:///etc/passwd")
        }
        #expect(try ManagedSingBoxController.validateSubscriptionURL("https://sub.example.com/feed").scheme == "https")
        #expect(try ManagedSingBoxController.validateSubscriptionURL("http://127.0.0.1:8080/sub").host == "127.0.0.1")
        #expect(try ManagedSingBoxController.validateSubscriptionURL("http://localhost:8080/sub").host == "localhost")
        #expect(try ManagedSingBoxController.validateSubscriptionURL("http://[::1]:8080/sub").scheme == "http")

        // 2. SHA-256 verification (known SHA-256 of empty Data)
        let sample = Data("sing-box-archive-payload".utf8)
        let expectedHex = "229e5a972404fd48215c2905dc77df9699194213191d179b0b12a216736026fd"
        let emptySHA = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
        #expect(
            ManagedSingBoxController.verifySHA256Checksum(
                data: Data(),
                checksumFileText: "\(emptySHA)  sing-box-1.13.0-darwin-arm64.tar.gz\n",
                expectedFilename: "sing-box-1.13.0-darwin-arm64.tar.gz"
            )
        )
        #expect(
            !ManagedSingBoxController.verifySHA256Checksum(
                data: sample,
                checksumFileText: "\(emptySHA)  sing-box-1.13.0-darwin-arm64.tar.gz\n",
                expectedFilename: "sing-box-1.13.0-darwin-arm64.tar.gz"
            )
        )
        #expect(
            !ManagedSingBoxController.verifySHA256Checksum(
                data: Data(),
                checksumFileText: "\(expectedHex)  other-file.tar.gz\n",
                expectedFilename: "sing-box-1.13.0-darwin-arm64.tar.gz"
            )
        )

        // 3. Exact argv[0]/comm matching (supports spaces in Application Support, rejects substring matches)
        let bin = "/Users/max/Library/Application Support/Himalaya/sing-box/bin/sing-box"
        let cfg = "/Users/max/Library/Application Support/Himalaya/sing-box/config/config.json"
        #expect(
            ManagedSingBoxController.matchesManagedSingBoxCommand(
                comm: bin,
                args: "\(bin) run -c \(cfg)",
                binaryPath: bin,
                configPath: cfg
            )
        )
        #expect(
            !ManagedSingBoxController.matchesManagedSingBoxCommand(
                comm: "/usr/bin/grep",
                args: "grep \(bin) -c \(cfg)",
                binaryPath: bin,
                configPath: cfg
            )
        )
        #expect(
            !ManagedSingBoxController.matchesManagedSingBoxCommand(
                comm: "\(bin)-other",
                args: "\(bin)-other run -c \(cfg)",
                binaryPath: bin,
                configPath: cfg
            )
        )
        #expect(
            !ManagedSingBoxController.matchesManagedSingBoxCommand(
                comm: bin,
                args: "\(bin) run -c \(cfg).bak",
                binaryPath: bin,
                configPath: cfg
            )
        )

        // 4. Local HTTP server for Fail-Closed proxy test + streaming >2MB rejection
        final class OneShotHTTPServer: @unchecked Sendable {
            let port: Int
            private let listenFD: Int32
            private let payload: Data

            init(payload: Data) throws {
                self.payload = payload
                let fd = socket(AF_INET, SOCK_STREAM, 0)
                guard fd >= 0 else { throw NSError(domain: "HTTPMock", code: 1) }
                var one: Int32 = 1
                _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
                var sin = sockaddr_in()
                sin.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                sin.sin_family = sa_family_t(AF_INET)
                sin.sin_port = 0
                sin.sin_addr.s_addr = inet_addr("127.0.0.1")
                let rc = withUnsafePointer(to: &sin) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
                guard rc == 0, listen(fd, 8) == 0 else {
                    _ = close(fd)
                    throw NSError(domain: "HTTPMock", code: 2)
                }
                var bound = sockaddr_in()
                var len = socklen_t(MemoryLayout<sockaddr_in>.size)
                _ = withUnsafeMutablePointer(to: &bound) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        getsockname(fd, $0, &len)
                    }
                }
                self.listenFD = fd
                self.port = Int(UInt16(bigEndian: bound.sin_port))

                let ready = DispatchSemaphore(value: 0)
                Thread { [fd, payload] in
                    ready.signal()
                    while true {
                        let client = accept(fd, nil, nil)
                        if client < 0 { break }
                        var noSigPipe: Int32 = 1
                        _ = setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
                        var reqBuf = [UInt8](repeating: 0, count: 1024)
                        _ = recv(client, &reqBuf, reqBuf.count, 0)
                        // Deliberately omit Content-Length (Transfer-Encoding: chunked or EOF-delimited) to test streaming cap
                        let header = Data("HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nConnection: close\r\n\r\n".utf8)
                        let full = header + payload
                        full.withUnsafeBytes { raw in
                            guard let base = raw.baseAddress else { return }
                            var off = 0
                            while off < raw.count {
                                let n = send(client, base.advanced(by: off), raw.count - off, 0)
                                if n <= 0 { break }
                                off += n
                            }
                        }
                        _ = close(client)
                    }
                }.start()
                ready.wait()
            }

            func stop() {
                _ = shutdown(listenFD, SHUT_RDWR)
                _ = close(listenFD)
            }
        }

        let dir = try makeTempDir("sub-sec")
        defer { try? FileManager.default.removeItem(at: dir) }
        let ctrl = ManagedSingBoxController(paths: AppSupportPaths(rootURL: dir))

        // 4a. Small loopback subscription succeeds directly, but MUST fail-closed when dead proxy is configured
        let smallServer = try OneShotHTTPServer(payload: Data("anytls://pw@1.1.1.1:443#OK\n".utf8))
        defer { smallServer.stop() }
        let directText = try await ctrl.fetchRemoteSubscription(
            urlString: "http://127.0.0.1:\(smallServer.port)/sub",
            proxyConfig: nil
        )
        #expect(directText.contains("anytls://"))

        let deadProxy = ProxyConfig(portMode: .mixed, host: "127.0.0.1", mixedPort: 65439, socksPort: 65439, httpPort: 65439, httpsPort: 65439)
        await #expect(throws: ManagedSingBoxError.self) {
            _ = try await ctrl.fetchRemoteSubscription(
                urlString: "http://127.0.0.1:\(smallServer.port)/sub",
                proxyConfig: deadProxy
            )
        }

        // 4b. Oversized (> 2 MB) streaming response is aborted immediately
        let oversizedServer = try OneShotHTTPServer(payload: Data(repeating: 0x41, count: ManagedSingBoxController.maxSubscriptionBytes + 8192))
        defer { oversizedServer.stop() }
        await #expect(throws: ManagedSingBoxError.self) {
            _ = try await ctrl.fetchRemoteSubscription(
                urlString: "http://127.0.0.1:\(oversizedServer.port)/big",
                proxyConfig: nil
            )
        }
    }

    @Test("InterposeTelemetryReceiver lifecycle, pause/resume/clear/retry, symlink/long-path hardening, stopSync unlink & TokenStore concurrency")
    func verifyInterposeTelemetryReceiverAndTokenStoreContracts() async throws {
        let dir = try makeTempDir("telem-rx")
        defer { try? FileManager.default.removeItem(at: dir) }

        // 1. TokenStore: 0-byte file self-heal + concurrent convergence + symlink rejection
        let tokenURL = dir.appendingPathComponent("telemetry.token")
        try Data().write(to: tokenURL) // Simulate crash-created 0-byte leftover
        let healed = try InterposeTelemetryTokenStore.loadOrCreate(at: tokenURL)
        #expect(healed != 0)

        let freshTokenURL = dir.appendingPathComponent("concurrent.token")
        let concurrentTokens = await withTaskGroup(of: UInt64?.self) { group in
            for _ in 0..<12 {
                group.addTask {
                    try? InterposeTelemetryTokenStore.loadOrCreate(at: freshTokenURL)
                }
            }
            var out: [UInt64] = []
            for await val in group {
                if let val { out.append(val) }
            }
            return out
        }
        #expect(concurrentTokens.count == 12)
        #expect(Set(concurrentTokens).count == 1, "All concurrent TokenStore callers MUST converge on 1 token")

        let symlinkToken = dir.appendingPathComponent("sym.token")
        try FileManager.default.createSymbolicLink(at: symlinkToken, withDestinationURL: freshTokenURL)
        #expect(throws: AtomicFileStoreError.self) {
            _ = try InterposeTelemetryTokenStore.loadOrCreate(at: symlinkToken)
        }

        // 2. Socket path > 103 bytes fails cleanly with .socketPathTooLong
        let longPath = URL(fileURLWithPath: "/" + String(repeating: "x", count: 110) + ".sock")
        let longRx = InterposeTelemetryReceiver(socketURL: longPath, fixedToken: 0x1234)
        longRx.start()
        for _ in 0..<40 where longRx.currentSnapshotSync().receiverState != .failed(.socketPathTooLong) {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(longRx.currentSnapshotSync().receiverState == .failed(.socketPathTooLong))
        longRx.stopSync()

        // 3. Regular file at socketURL fails with .insecureDirectory, then recovers via retry() once removed
        let paths = AppSupportPaths(rootURL: dir)
        let sockURL = paths.interposeTelemetrySocketURL
        try? FileManager.default.removeItem(at: sockURL)
        try Data("not-a-socket".utf8).write(to: sockURL)
        defer { try? FileManager.default.removeItem(at: sockURL) }

        let rx = InterposeTelemetryReceiver(socketURL: sockURL, fixedToken: healed, capacity: 100)
        rx.start()
        for _ in 0..<40 where rx.currentSnapshotSync().receiverState != .failed(.insecureDirectory) {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(rx.currentSnapshotSync().receiverState == .failed(.insecureDirectory))

        try FileManager.default.removeItem(at: sockURL)
        rx.retry()
        for _ in 0..<40 where rx.currentSnapshotSync().receiverState != .listening {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(rx.currentSnapshotSync().receiverState == .listening)

        // Helper to send a valid 256B binary datagram to sockURL
        func sendTestPacket(kind: InjectionTelemetryKind, target: String) {
            let pkt = InjectionTelemetryPacketCodec.encode(
                InjectionTelemetryEvent(
                    id: 0,
                    timestamp: Date(),
                    kind: kind,
                    phase: kind == .tcpError ? .socks5Handshake : .none,
                    pid: 123,
                    errNo: kind == .tcpError ? ECONNREFUSED : 0,
                    port: 443,
                    processName: "TestProc",
                    target: target
                ),
                token: healed
            )
            let fd = socket(AF_UNIX, SOCK_DGRAM, 0)
            guard fd >= 0 else { return }
            defer { _ = close(fd) }
            var sun = sockaddr_un()
            sun.sun_family = sa_family_t(AF_UNIX)
            sun.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
            let bytes = Array(sockURL.path.utf8)
            withUnsafeMutableBytes(of: &sun.sun_path) { raw in
                raw.initializeMemory(as: UInt8.self, repeating: 0)
                for (idx, b) in bytes.enumerated() { raw[idx] = b }
            }
            pkt.withUnsafeBytes { buf in
                withUnsafePointer(to: &sun) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                        _ = sendto(fd, buf.baseAddress, buf.count, 0, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
                    }
                }
            }
        }

        // 4. Pause freezes visible entries while background stats & pendingWhilePausedCount keep incrementing
        sendTestPacket(kind: .tcpProxy, target: "before-pause.example")
        for _ in 0..<40 where rx.currentSnapshotSync().entries.count < 1 {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(rx.currentSnapshotSync().entries.count == 1)

        rx.pause()
        for _ in 0..<40 where rx.currentSnapshotSync().receiverState != .paused {
            try await Task.sleep(for: .milliseconds(5))
        }
        sendTestPacket(kind: .tcpError, target: "during-pause.example")
        for _ in 0..<40 where rx.currentSnapshotSync().pendingWhilePausedCount < 1 {
            try await Task.sleep(for: .milliseconds(5))
        }
        let pausedSnap = rx.currentSnapshotSync()
        #expect(pausedSnap.entries.count == 1, "Paused snapshot MUST freeze visible entries")
        #expect(pausedSnap.pendingWhilePausedCount == 1)
        #expect(pausedSnap.stats.errorCount == 1, "Error stats MUST keep updating while paused")

        rx.resume()
        for _ in 0..<40 where rx.currentSnapshotSync().entries.count < 2 {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(rx.currentSnapshotSync().entries.count == 2)
        #expect(rx.currentSnapshotSync().pendingWhilePausedCount == 0)

        rx.clear()
        for _ in 0..<40 where !rx.currentSnapshotSync().entries.isEmpty {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(rx.currentSnapshotSync().stats.totalEvents == 0)

        // 5. stopSync() synchronously unlinks socket before returning
        rx.stopSync()
        #expect(rx.currentSnapshotSync().receiverState == .stopped)
        #expect(!FileManager.default.fileExists(atPath: sockURL.path), "stopSync() MUST synchronously unlink bound socket")
    }
}
