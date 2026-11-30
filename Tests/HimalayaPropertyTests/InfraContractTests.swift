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

    @Test("10. ProxyAutoDetector scans 3 ports concurrently in <1800ms (vs 2400ms serial worst-case) and finds mock SOCKS5")
    func autoDetectorFastScan() async throws {
        let srv = try EphemeralMockServer(behavior: .socks5NoAuth)
        defer { srv.stop() }
        let specs = [
            ProxyAutoDetector.ProbeSpec(preset: .singBox, portMode: .mixed, socksPort: srv.port, httpPort: srv.port, httpsPort: srv.port),
            ProxyAutoDetector.ProbeSpec(preset: .mihomo, portMode: .mixed, socksPort: 65430, httpPort: 65430, httpsPort: 65430),
            ProxyAutoDetector.ProbeSpec(preset: .clashVerge, portMode: .mixed, socksPort: 65431, httpPort: 65431, httpsPort: 65431)
        ]
        let t0 = CFAbsoluteTimeGetCurrent()
        let found = await ProxyAutoDetector.scan(specs: specs, timeoutMs: 800)
        let elapsedMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
        #expect(found.count == 1)
        let first = try #require(found.first)
        #expect(first.socksPort == srv.port)
        #expect(elapsedMs < 1800.0)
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

        let firstJSON = try await ctrl.compileValidateAndInstallConfig(profile: goodProfile, resolvePublicIPv4: false)
        #expect(firstJSON.contains("N1"))
        #expect(await ctrl.readCurrentConfigText() == firstJSON)

        // Second compilation fails check -> original config.json MUST remain untouched!
        var badProfile = goodProfile
        badProfile.customTemplateJSON = "{\"inbounds\":[],\"outbounds\":[\"REJECT_ME\",\"{{SUBSCRIPTION_OUTBOUNDS}}\"]}"
        await #expect(throws: ManagedSingBoxError.self) {
            _ = try await ctrl.compileValidateAndInstallConfig(profile: badProfile, resolvePublicIPv4: false)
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

    @Test("19. Real sing-box binary validates failClosed2081 & smartRouting2081 across all 6 protocols + node-hosts")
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

        let resolvedNodeHosts: [String: [String]] = [
            "anytls.example.com": ["1.1.1.1"],
            "vless.example.com": ["8.8.8.8", "8.8.4.4"],
            "hy2.example.com": ["9.9.9.9"]
        ]

        for mode in [SingBoxRoutingMode.failClosed2081, SingBoxRoutingMode.smartRouting2081] {
            let profile = SingBoxProfileConfig(
                listenPort: 2081,
                routingMode: mode,
                parsedNodes: nodes
            )
            let compiled = try SingBoxTemplateCompiler.compile(
                profile: profile,
                resolvedNodeHosts: resolvedNodeHosts,
                singBoxVersion: version
            )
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
}
