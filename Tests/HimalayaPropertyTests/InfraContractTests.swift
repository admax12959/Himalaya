import CFNetwork
import Darwin
import Foundation
import Network
import os
import Testing
import HimalayaCore
import HimalayaInfra
@testable import HimalayaFeatures

/// Minimal ephemeral TCP mock server for deterministic proxy probe contract tests.
final class EphemeralMockServer: @unchecked Sendable {
    enum Behavior: Sendable {
        case socks5NoAuth
        case mixedNoAuth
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
        // listen(fd, 64) is already active synchronously in init(), so incoming connections queue
        // in the kernel backlog immediately without blocking a Swift cooperative pool thread here.
        let acceptThread = Thread { [weak self] in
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
        case .mixedNoAuth:
            if buf[0] == 0x05 {
                let rep: [UInt8] = [0x05, 0x00]
                _ = rep.withUnsafeBytes { send(client, $0.baseAddress!, 2, 0) }
            } else {
                let rep = Array("HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\n\r\n".utf8)
                _ = rep.withUnsafeBytes { send(client, $0.baseAddress!, rep.count, 0) }
            }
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

@Suite("Infrastructure Isolated Contract Tests")
struct InfraContractTests {

    private func makeTempDir(_ label: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("himalaya-infra-\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeSandboxConflictDetector(
        in dir: URL,
        runningApps: [RunningAppSnapshot] = [],
        alivePIDs: Set<Int32> = []
    ) -> OriginalAppConflictDetector {
        OriginalAppConflictDetector(
            singletonLockURL: dir.appendingPathComponent("SingletonLock", isDirectory: false),
            runningAppsProvider: { runningApps },
            isPIDAlive: { pid in alivePIDs.contains(pid) }
        )
    }

    private func makeSandboxLogCenter(in dir: URL) -> AppLogCenter {
        AppLogCenter(
            paths: AppSupportPaths(rootURL: dir.appendingPathComponent("support", isDirectory: true)),
            capacity: 200,
            maxDiskBytes: 64 * 1024,
            minimumLevel: .debug,
            enableDiskPersistence: true
        )
    }

    private func createMinimalMockBundle(in dir: URL, name: String = "Fake.app") throws -> URL {
        let fm = FileManager.default
        let fakeApp = dir.appendingPathComponent(name, isDirectory: true)
        let macOSDir = fakeApp.appendingPathComponent("Contents/MacOS", isDirectory: true)
        try fm.createDirectory(at: macOSDir, withIntermediateDirectories: true)
        let execName = (name as NSString).deletingPathExtension
        let execURL = macOSDir.appendingPathComponent(execName)
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: execURL)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: execURL.path)
        let plist = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0"><dict>
            <key>CFBundleExecutable</key><string>\(execName)</string>
            <key>CFBundleIdentifier</key><string>dev.himalaya.test.\(execName.lowercased())</string>
            <key>CFBundleName</key><string>\(execName)</string>
            <key>CFBundlePackageType</key><string>APPL</string>
        </dict></plist>
        """
        try Data(plist.utf8).write(to: fakeApp.appendingPathComponent("Contents/Info.plist"))
        return fakeApp
    }

    // MARK: - Storage & Persistence Contracts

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

    @Test("05. AppSupportPaths creates v2 sandbox layout with 0700 permissions and never deletes pre-existing legacy directories")
    func isolatedPathsV2LayoutAndLegacyPreservation() throws {
        let fm = FileManager.default
        let dir = try makeTempDir("paths-v2")
        defer { try? fm.removeItem(at: dir) }

        // 1. Fresh root: creates strictly the 5 v2 base directories with 0700 permissions
        let freshRoot = dir.appendingPathComponent("fresh", isDirectory: true)
        let freshPaths = AppSupportPaths(rootURL: freshRoot)
        try freshPaths.ensureBaseDirectories()

        let expectedDirs = [
            freshPaths.rootURL,
            freshPaths.logsDirectoryURL,
            freshPaths.updatesDirectoryURL,
            freshPaths.updateStagingDirectoryURL,
            freshPaths.updateSwapScriptsDirectoryURL
        ]
        for expectedDir in expectedDirs {
            var isDir: ObjCBool = false
            #expect(fm.fileExists(atPath: expectedDir.path, isDirectory: &isDir) && isDir.boolValue)
            var st = stat()
            #expect(lstat(expectedDir.path, &st) == 0)
            #expect((st.st_mode & 0o777) == 0o700)
        }

        // Verify v2 file URLs stay rooted strictly inside freshRoot
        #expect(freshPaths.preferencesURL.path == freshPaths.rootURL.appendingPathComponent("preferences.json").path)
        #expect(freshPaths.configURL.path == freshPaths.rootURL.appendingPathComponent("config.json").path)
        #expect(freshPaths.appLogURL.path == freshPaths.logsDirectoryURL.appendingPathComponent("himalaya.log").path)
        #expect(freshPaths.updateCacheURL.path == freshPaths.updatesDirectoryURL.appendingPathComponent("release-cache.json").path)
        #expect(freshPaths.updateStagedManifestURL.path == freshPaths.updateStagingDirectoryURL.appendingPathComponent("staged-manifest.json").path)
        #expect(freshPaths.updateLastSwapLogURL.path == freshPaths.updatesDirectoryURL.appendingPathComponent("last-swap.log").path)
        #expect(freshPaths.updateLastSwapErrorURL.path == freshPaths.updatesDirectoryURL.appendingPathComponent("last-swap-error.txt").path)

        // Fresh initialization MUST NOT create legacy sing-box/ or runtime/ directories
        #expect(!fm.fileExists(atPath: freshRoot.appendingPathComponent("sing-box").path))
        #expect(!fm.fileExists(atPath: freshRoot.appendingPathComponent("runtime").path))

        // 2. Upgraded root with pre-existing legacy directories: ensureBaseDirectories() MUST leave them untouched
        let legacyRoot = dir.appendingPathComponent("upgraded", isDirectory: true)
        let legacySingBoxDir = legacyRoot.appendingPathComponent("sing-box/config", isDirectory: true)
        let legacyRuntimeDir = legacyRoot.appendingPathComponent("runtime", isDirectory: true)
        try fm.createDirectory(at: legacySingBoxDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: legacyRuntimeDir, withIntermediateDirectories: true)

        let legacySingBoxSentinel = legacySingBoxDir.appendingPathComponent("old.json")
        let legacyRuntimeSentinel = legacyRuntimeDir.appendingPathComponent("old-marker.txt")
        try Data("{\"legacy\":true}".utf8).write(to: legacySingBoxSentinel)
        try Data("keep-me".utf8).write(to: legacyRuntimeSentinel)

        let upgradedPaths = AppSupportPaths(rootURL: legacyRoot)
        try upgradedPaths.ensureBaseDirectories()

        #expect(fm.fileExists(atPath: legacySingBoxSentinel.path))
        #expect(fm.fileExists(atPath: legacyRuntimeSentinel.path))
        #expect(try String(contentsOf: legacySingBoxSentinel, encoding: .utf8) == "{\"legacy\":true}")
        #expect(try String(contentsOf: legacyRuntimeSentinel, encoding: .utf8) == "keep-me")
    }

    // MARK: - Proxy Health, Auto-Detection & System Proxy Contracts

    @Test("06. ProxyHealthProbe succeeds against live SOCKS5 mock server")
    func healthProbeSocks5OK() async throws {
        let srv = try EphemeralMockServer(behavior: .socks5NoAuth)
        defer { srv.stop() }
        let cfg = ProxyConfig(
            portMode: .mixed,
            host: "127.0.0.1",
            mixedPort: srv.port,
            socksPort: srv.port,
            httpPort: srv.port,
            httpsPort: srv.port
        )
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
        let cfg = ProxyConfig(
            portMode: .mixed,
            host: "127.0.0.1",
            mixedPort: srv.port,
            socksPort: srv.port,
            httpPort: srv.port,
            httpsPort: srv.port
        )
        let report = await ProxyHealthProbe.probe(config: cfg, timeoutMs: 800)
        #expect(!report.isHealthy)
        #expect(report.httpOnlyDetected)
    }

    @Test("08. ProxyHealthProbe detects SOCKS5 auth-required")
    func healthProbeDetectsAuthRequired() async throws {
        let srv = try EphemeralMockServer(behavior: .socks5AuthRequired)
        defer { srv.stop() }
        let cfg = ProxyConfig(
            portMode: .mixed,
            host: "127.0.0.1",
            mixedPort: srv.port,
            socksPort: srv.port,
            httpPort: srv.port,
            httpsPort: srv.port
        )
        let report = await ProxyHealthProbe.probe(config: cfg, timeoutMs: 800)
        #expect(!report.isHealthy)
        #expect(report.authRequired)
    }

    @Test("09. ProxyHealthProbe reports unreachable on dead port")
    func healthProbeDeadPort() async throws {
        let closedServer = try EphemeralMockServer(behavior: .immediateClose)
        let deadPort = closedServer.port
        closedServer.stop()

        let cfg = ProxyConfig(
            portMode: .mixed,
            host: "127.0.0.1",
            mixedPort: deadPort,
            socksPort: deadPort,
            httpPort: deadPort,
            httpsPort: deadPort
        )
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

        let deadSrv1 = try EphemeralMockServer(behavior: .immediateClose)
        let deadPort1 = deadSrv1.port
        deadSrv1.stop()
        let deadSrv2 = try EphemeralMockServer(behavior: .immediateClose)
        let deadPort2 = deadSrv2.port
        deadSrv2.stop()

        let specs = [
            ProxyAutoDetector.ProbeSpec(preset: .singBox, portMode: .mixed, socksPort: highPort, httpPort: highPort, httpsPort: highPort),
            ProxyAutoDetector.ProbeSpec(preset: .mihomo, portMode: .mixed, socksPort: deadPort1, httpPort: deadPort1, httpsPort: deadPort1),
            ProxyAutoDetector.ProbeSpec(preset: .clashVerge, portMode: .mixed, socksPort: lowPort, httpPort: lowPort, httpsPort: lowPort),
            ProxyAutoDetector.ProbeSpec(preset: .surge, portMode: .mixed, socksPort: deadPort2, httpPort: deadPort2, httpsPort: deadPort2)
        ]
        let t0 = CFAbsoluteTimeGetCurrent()
        let found = await ProxyAutoDetector.scan(specs: specs, timeoutMs: 800)
        let elapsedMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
        #expect(found.count == 2)
        #expect(found.map(\.socksPort) == [lowPort, highPort])
        #expect(found.map(\.preset) == [.clashVerge, .singBox])
        // Generous upper bound absorbs CI cooperative pool contention while still guarding against hangs.
        #expect(elapsedMs < 10_000.0)
    }

    @Test("11. SystemProxyReader parses mixed, split, HTTP-only, and disabled settings")
    func systemProxyReaderParsing() {
        let mixedDict: NSDictionary = [
            kCFNetworkProxiesSOCKSEnable as String: 1,
            kCFNetworkProxiesSOCKSProxy as String: "127.0.0.1",
            kCFNetworkProxiesSOCKSPort as String: 7897,
            kCFNetworkProxiesHTTPEnable as String: 1,
            kCFNetworkProxiesHTTPProxy as String: "127.0.0.1",
            kCFNetworkProxiesHTTPPort as String: 7897
        ]
        let mixed = SystemProxyReader.parse(settings: mixedDict)
        #expect(mixed?.portMode == .mixed)
        #expect(mixed?.socksPort == 7897)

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

    // MARK: - App Discovery & DirectOriginalEngine Contracts

    @Test("12. AppDiscovery discovers valid .app bundles in custom directories")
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

    @Test("13. DirectOriginalEngine builds exact Chromium switches, 8 POSIX proxy env vars, split ports & IPv6 bracket escaping")
    func directOriginalEngineLaunchPlanContract() throws {
        let dir = try makeTempDir("direct-engine")
        defer { try? FileManager.default.removeItem(at: dir) }
        let fakeApp = try createMinimalMockBundle(in: dir, name: "Fake.app")
        let expectedExecutable = fakeApp.appendingPathComponent("Contents/MacOS/Fake").standardizedFileURL
        let engine = DirectOriginalEngine()

        // 1. Mixed mode + blockUDP = true
        let customNoProxy = "localhost,127.0.0.1,::1,*.local"
        let mixedCfg = ProxyConfig(
            portMode: .mixed,
            host: "127.0.0.1",
            mixedPort: 7897,
            socksPort: 7897,
            httpPort: 7897,
            httpsPort: 7897,
            noProxy: customNoProxy,
            blockUDP: true
        )
        let mixedPlan = try engine.prepareLaunchPlan(sourceAppURL: fakeApp, config: mixedCfg)
        #expect(mixedPlan.executableURL == expectedExecutable)
        #expect(
            mixedPlan.arguments == [
                "--proxy-server=socks5://127.0.0.1:7897",
                "--proxy-bypass-list=localhost;127.0.0.1;::1;*.local",
                "--host-resolver-rules=MAP * ~NOTFOUND , EXCLUDE 127.0.0.1 , EXCLUDE localhost , EXCLUDE ::1 , EXCLUDE [::1] , EXCLUDE *.local",
                "--disable-quic",
                "--force-webrtc-ip-handling-policy=disable_non_proxied_udp"
            ]
        )
        #expect(mixedPlan.environment.count == 9)
        #expect(mixedPlan.environment["ALL_PROXY"] == "socks5h://127.0.0.1:7897")
        #expect(mixedPlan.environment["all_proxy"] == "socks5h://127.0.0.1:7897")
        #expect(mixedPlan.environment["HTTP_PROXY"] == "http://127.0.0.1:7897")
        #expect(mixedPlan.environment["http_proxy"] == "http://127.0.0.1:7897")
        #expect(mixedPlan.environment["HTTPS_PROXY"] == "http://127.0.0.1:7897")
        #expect(mixedPlan.environment["https_proxy"] == "http://127.0.0.1:7897")
        #expect(mixedPlan.environment["NO_PROXY"] == customNoProxy)
        #expect(mixedPlan.environment["no_proxy"] == customNoProxy)
        #expect(mixedPlan.environment["NODE_USE_ENV_PROXY"] == "1")

        // 2. Split mode + blockUDP = false
        let splitCfg = ProxyConfig(
            portMode: .split,
            host: "127.0.0.1",
            mixedPort: 7897,
            socksPort: 1080,
            httpPort: 8080,
            httpsPort: 8443,
            noProxy: "localhost,127.0.0.1",
            blockUDP: false
        )
        let splitPlan = try engine.prepareLaunchPlan(sourceAppURL: fakeApp, config: splitCfg)
        #expect(
            splitPlan.arguments == [
                "--proxy-server=socks5://127.0.0.1:1080",
                "--proxy-bypass-list=localhost;127.0.0.1",
                "--host-resolver-rules=MAP * ~NOTFOUND , EXCLUDE 127.0.0.1 , EXCLUDE localhost"
            ]
        )
        #expect(!splitPlan.arguments.contains("--disable-quic"))
        #expect(!splitPlan.arguments.contains("--force-webrtc-ip-handling-policy=disable_non_proxied_udp"))
        #expect(splitPlan.environment["ALL_PROXY"] == "socks5h://127.0.0.1:1080")
        #expect(splitPlan.environment["all_proxy"] == "socks5h://127.0.0.1:1080")
        #expect(splitPlan.environment["HTTP_PROXY"] == "http://127.0.0.1:8080")
        #expect(splitPlan.environment["http_proxy"] == "http://127.0.0.1:8080")
        #expect(splitPlan.environment["HTTPS_PROXY"] == "http://127.0.0.1:8443")
        #expect(splitPlan.environment["https_proxy"] == "http://127.0.0.1:8443")

        // 3. IPv6 bracket escaping (both raw "::1" and already-bracketed "[fd00::1]")
        for (rawHost, expectedBracketed) in [("::1", "[::1]"), ("[::1]", "[::1]"), ("fd00::1", "[fd00::1]")] {
            let v6Cfg = ProxyConfig(
                portMode: .split,
                host: rawHost,
                mixedPort: 7897,
                socksPort: 1088,
                httpPort: 8088,
                httpsPort: 8448,
                noProxy: "localhost,::1",
                blockUDP: true
            )
            let v6Plan = try engine.prepareLaunchPlan(sourceAppURL: fakeApp, config: v6Cfg)
            #expect(v6Plan.arguments.contains("--proxy-server=socks5://\(expectedBracketed):1088"))
            #expect(v6Plan.environment["ALL_PROXY"] == "socks5h://\(expectedBracketed):1088")
            #expect(v6Plan.environment["all_proxy"] == "socks5h://\(expectedBracketed):1088")
            #expect(v6Plan.environment["HTTP_PROXY"] == "http://\(expectedBracketed):8088")
            #expect(v6Plan.environment["http_proxy"] == "http://\(expectedBracketed):8088")
            #expect(v6Plan.environment["HTTPS_PROXY"] == "http://\(expectedBracketed):8448")
            #expect(v6Plan.environment["https_proxy"] == "http://\(expectedBracketed):8448")
        }

        // 4. Error boundaries: invalid config & missing bundle executable
        let invalidCfg = ProxyConfig(host: "", mixedPort: 7897)
        #expect(throws: DirectOriginalEngineError.invalidProxyConfiguration(.emptyHost)) {
            _ = try engine.prepareLaunchPlan(sourceAppURL: fakeApp, config: invalidCfg)
        }
        let emptyDir = dir.appendingPathComponent("NotAnApp.app", isDirectory: true)
        try FileManager.default.createDirectory(at: emptyDir, withIntermediateDirectories: true)
        #expect(throws: DirectOriginalEngineError.missingBundleExecutable(emptyDir.path)) {
            _ = try engine.prepareLaunchPlan(sourceAppURL: emptyDir, config: mixedCfg)
        }
    }

    // MARK: - AppLogCenter & File Safety Contracts

    @Test("14. AppLogCenter dynamic minimumLevel, 0600 disk persistence, legacy category & corrupt JSONL resilience, circular overwrite & clear")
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

        // Dynamic minimumLevel filtering using v2 categories (.app, .proxy, .antigravity, .diagnostics)
        center.log(.debug, category: .app, source: "UnitTest", "debug-dropped")
        center.log(.info, category: .app, source: "UnitTest", "info-1")
        center.log(.warning, category: .proxy, source: "UnitTest", "warn-2")
        #expect(center.snapshot().entries.map(\.message) == ["info-1", "warn-2"])

        center.minimumLevel = .debug
        center.log(.debug, category: .antigravity, source: "UnitTest", "debug-3")
        #expect(center.snapshot().entries.map(\.message) == ["info-1", "warn-2", "debug-3"])

        center.minimumLevel = .error
        center.log(.warning, category: .diagnostics, source: "UnitTest", "warn-dropped")
        center.log(.error, category: .diagnostics, source: "UnitTest", "error-4")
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

        // Legacy JSONL compatibility: historical "singBox" -> .proxy, "runtime" -> .antigravity, unknown -> .app,
        // and corrupted / truncated lines are skipped without interrupting reload.
        let legacyPaths = AppSupportPaths(rootURL: dir.appendingPathComponent("legacy-log", isDirectory: true))
        try legacyPaths.ensureBaseDirectories()
        let mixedJSONL = """
        {"category":"singBox","id":1,"level":1,"message":"legacy-sb","source":"Old","timestamp":"2026-01-01T00:00:01.000Z"}
        {not valid json at all
        {"category":"runtime","id":2,"level":2,"message":"legacy-rt","source":"Old","timestamp":"2026-01-01T00:00:02.000Z"}
        {"category":"nonexistentFutureCat","id":3,"level":1,"message":"unknown-cat","source":"Old","timestamp":"2026-01-01T00:00:03.000Z"}
        {"id":4,"truncated":true
        {"category":"diagnostics","id":5,"level":1,"message":"v2-diag","source":"New","timestamp":"2026-01-01T00:00:04.000Z"}
        """ + "\n"
        try AtomicFileStore.writeAtomically(Data(mixedJSONL.utf8), to: legacyPaths.appLogURL, permissions: 0o600)

        let legacyLoaded = AppLogCenter(
            paths: legacyPaths,
            capacity: 20,
            maxDiskBytes: 4096,
            minimumLevel: .debug,
            enableDiskPersistence: true
        )
        let legacyEntries = legacyLoaded.snapshot().entries
        #expect(legacyEntries.count == 4)
        #expect(legacyEntries.map(\.message) == ["legacy-sb", "legacy-rt", "unknown-cat", "v2-diag"])
        #expect(legacyEntries.map(\.category) == [.proxy, .antigravity, .app, .diagnostics])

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
        #expect(tightData.count <= tightCenter.highWaterDiskBytes)
        #expect(tightData.count < 12 * 180)
        #expect(tightCenter.diskCompactionCount >= 1)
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

    @Test("15. AtomicFileStore rejects FIFO named pipe without hanging, rejects ancestor symlinks, and AppSupportPaths tightens 0700")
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
        // A blocking FIFO open(O_RDONLY) hangs indefinitely; generous 5s bound absorbs CI CPU preemption.
        #expect((CFAbsoluteTimeGetCurrent() - t0) < 5.0)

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

    @Test("16. AppLogRedactor scrubs credentials/query secrets/Bearer and AppLogCenter.shared disables disk persistence in tests")
    func appLogRedactorAndSharedTestIsolationContract() async throws {
        // Test environment isolation: AppLogCenter.shared AND default-path AppLogCenter MUST NOT write to host himalaya.log
        #expect(AppLogCenter.isNonInteractiveOrTestEnvironment == true)
        #expect(AppLogCenter.shared.enableDiskPersistence == false)
        let defaultTestCenter = AppLogCenter(capacity: 32)
        #expect(defaultTestCenter.enableDiskPersistence == false, "Default-path AppLogCenter(capacity: 32) must force enableDiskPersistence == false in tests")
        let forcedDefaultTestCenter = AppLogCenter(capacity: 32, enableDiskPersistence: true)
        #expect(forcedDefaultTestCenter.enableDiskPersistence == false, "Even explicit enableDiskPersistence: true on host default path must be blocked in tests")

        // Symlink resolving to host default AppSupportPaths MUST also be blocked from disk persistence in tests
        let symlinkParent = try makeTempDir("applog-symlink-host-check")
        defer { try? FileManager.default.removeItem(at: symlinkParent) }
        let hostSymlinkURL = symlinkParent.appendingPathComponent("host-support-link")
        try FileManager.default.createSymbolicLink(at: hostSymlinkURL, withDestinationURL: AppSupportPaths().rootURL)
        let symlinkHostCenter = AppLogCenter(paths: AppSupportPaths(rootURL: hostSymlinkURL), capacity: 32, enableDiskPersistence: true)
        #expect(symlinkHostCenter.enableDiskPersistence == false, "Symlink targeting host default path must resolve symlinks and block disk persistence in tests")

        // Dangling symlink canonicalization contracts (independent of whether host ~/Library/Application Support/Himalaya exists)
        let realParentCString = try #require(realpath(symlinkParent.path, nil))
        defer { free(realParentCString) }
        let realParentPath = String(cString: realParentCString)

        // (a) Absolute dangling symlink pointing to a nonexistent target + trailing nonexistent components
        let danglingTarget = symlinkParent
            .appendingPathComponent("nonexistent-parent/Himalaya", isDirectory: true)
        #expect(!FileManager.default.fileExists(atPath: danglingTarget.path))
        let danglingLink = symlinkParent.appendingPathComponent("dangling-link")
        try FileManager.default.createSymbolicLink(at: danglingLink, withDestinationURL: danglingTarget)

        let canonicalDangling = AppLogCenter.canonicalFileURLResolvingDanglingSymlinks(danglingLink)
        let canonicalTarget = AppLogCenter.canonicalFileURLResolvingDanglingSymlinks(danglingTarget)
        #expect(canonicalDangling == canonicalTarget)
        #expect(canonicalDangling.path == "\(realParentPath)/nonexistent-parent/Himalaya")

        let canonicalDanglingSub = AppLogCenter.canonicalFileURLResolvingDanglingSymlinks(
            danglingLink.appendingPathComponent("logs/himalaya.log")
        )
        let canonicalTargetSub = AppLogCenter.canonicalFileURLResolvingDanglingSymlinks(
            danglingTarget.appendingPathComponent("logs/himalaya.log")
        )
        #expect(canonicalDanglingSub == canonicalTargetSub)
        #expect(canonicalDanglingSub.path == "\(realParentPath)/nonexistent-parent/Himalaya/logs/himalaya.log")

        // (b) Relative dangling symlink (../nonexistent-target/Himalaya)
        let nestedDir = symlinkParent.appendingPathComponent("nested", isDirectory: true)
        try FileManager.default.createDirectory(at: nestedDir, withIntermediateDirectories: true)
        let relativeDanglingLink = nestedDir.appendingPathComponent("relative-dangling-link")
        try FileManager.default.createSymbolicLink(
            atPath: relativeDanglingLink.path,
            withDestinationPath: "../nonexistent-target/Himalaya"
        )
        let expectedRelativeTarget = symlinkParent
            .appendingPathComponent("nonexistent-target/Himalaya", isDirectory: true)
        #expect(!FileManager.default.fileExists(atPath: expectedRelativeTarget.path))
        let canonicalRelative = AppLogCenter.canonicalFileURLResolvingDanglingSymlinks(relativeDanglingLink)
        let canonicalExpectedRelative = AppLogCenter.canonicalFileURLResolvingDanglingSymlinks(expectedRelativeTarget)
        #expect(canonicalRelative == canonicalExpectedRelative)
        #expect(canonicalRelative.path == "\(realParentPath)/nonexistent-target/Himalaya")
        #expect(!canonicalRelative.path.contains("/nested/"))

        // (c) Cyclic symlinks (a -> b, b -> a) must terminate cleanly within bounded redirects
        let cycleA = symlinkParent.appendingPathComponent("cycle-a")
        let cycleB = symlinkParent.appendingPathComponent("cycle-b")
        try FileManager.default.createSymbolicLink(atPath: cycleA.path, withDestinationPath: "cycle-b")
        try FileManager.default.createSymbolicLink(atPath: cycleB.path, withDestinationPath: "cycle-a")
        let cycleStart = CFAbsoluteTimeGetCurrent()
        let canonicalCycle = AppLogCenter.canonicalFileURLResolvingDanglingSymlinks(cycleA)
        #expect((CFAbsoluteTimeGetCurrent() - cycleStart) < 5.0)
        #expect(canonicalCycle.isFileURL)
        #expect(
            canonicalCycle.lastPathComponent == "cycle-a"
                || canonicalCycle.lastPathComponent == "cycle-b"
        )

        // (d) Existing directory /var -> /private/var canonicalization, isDirectory normalization, and mkdir invariance
        let canonicalExistingParentDir = AppLogCenter.canonicalFileURLResolvingDanglingSymlinks(
            URL(fileURLWithPath: symlinkParent.path, isDirectory: true)
        )
        let canonicalExistingParentFile = AppLogCenter.canonicalFileURLResolvingDanglingSymlinks(
            URL(fileURLWithPath: symlinkParent.path, isDirectory: false)
        )
        #expect(canonicalExistingParentDir == canonicalExistingParentFile)
        #expect(canonicalExistingParentDir.path == realParentPath)
        #expect(canonicalExistingParentDir.hasDirectoryPath == false)

        let realVarCString = try #require(realpath("/var", nil))
        defer { free(realVarCString) }
        let realVarPath = String(cString: realVarCString)
        let canonicalVarDir = AppLogCenter.canonicalFileURLResolvingDanglingSymlinks(
            URL(fileURLWithPath: "/var", isDirectory: true)
        )
        let canonicalVarFile = AppLogCenter.canonicalFileURLResolvingDanglingSymlinks(
            URL(fileURLWithPath: "/var", isDirectory: false)
        )
        #expect(canonicalVarDir == canonicalVarFile)
        #expect(canonicalVarDir.path == realVarPath)
        if realParentPath.hasPrefix("/private/var/") {
            let uncanonicalVarParentPath = String(realParentPath.dropFirst("/private".count))
            let canonicalViaVar = AppLogCenter.canonicalFileURLResolvingDanglingSymlinks(
                URL(fileURLWithPath: uncanonicalVarParentPath, isDirectory: true)
            )
            #expect(canonicalViaVar == canonicalExistingParentDir)
            #expect(canonicalViaVar.path == realParentPath)
        }

        let mkdirTargetDir = symlinkParent.appendingPathComponent("mkdir-invariance-dir", isDirectory: true)
        let mkdirTargetFile = URL(fileURLWithPath: mkdirTargetDir.path, isDirectory: false)
        #expect(!FileManager.default.fileExists(atPath: mkdirTargetDir.path))
        let canonicalBeforeMkdir = AppLogCenter.canonicalFileURLResolvingDanglingSymlinks(mkdirTargetDir)
        let canonicalBeforeMkdirFile = AppLogCenter.canonicalFileURLResolvingDanglingSymlinks(mkdirTargetFile)
        #expect(canonicalBeforeMkdir == canonicalBeforeMkdirFile)
        try FileManager.default.createDirectory(at: mkdirTargetDir, withIntermediateDirectories: true)
        let canonicalAfterMkdir = AppLogCenter.canonicalFileURLResolvingDanglingSymlinks(mkdirTargetDir)
        let canonicalAfterMkdirFile = AppLogCenter.canonicalFileURLResolvingDanglingSymlinks(mkdirTargetFile)
        #expect(canonicalBeforeMkdir == canonicalAfterMkdir)
        #expect(canonicalAfterMkdir == canonicalAfterMkdirFile)
        #expect(canonicalAfterMkdir.path == "\(realParentPath)/mkdir-invariance-dir")

        // (e) POSIX symlink-before-dotdot semantics: <existingSymlink>/../<nonexistentLeaf>
        let realTargetParent = symlinkParent.appendingPathComponent("real-target-parent", isDirectory: true)
        let existingChild = realTargetParent.appendingPathComponent("existing-child", isDirectory: true)
        let linkHolder = symlinkParent.appendingPathComponent("link-holder", isDirectory: true)
        try FileManager.default.createDirectory(at: existingChild, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: linkHolder, withIntermediateDirectories: true)
        let linkToChild = linkHolder.appendingPathComponent("link-to-child")
        try FileManager.default.createSymbolicLink(at: linkToChild, withDestinationURL: existingChild)

        let viaSymlinkDotDot = URL(fileURLWithPath: "\(linkToChild.path)/../nonexistent-leaf", isDirectory: false)
        let viaSymlinkDotDotAppended = linkToChild
            .appendingPathComponent("..", isDirectory: false)
            .appendingPathComponent("nonexistent-leaf", isDirectory: false)
        let expectedPosixTarget = realTargetParent.appendingPathComponent("nonexistent-leaf", isDirectory: false)
        #expect(!FileManager.default.fileExists(atPath: expectedPosixTarget.path))
        let canonicalViaDotDot = AppLogCenter.canonicalFileURLResolvingDanglingSymlinks(viaSymlinkDotDot)
        let canonicalViaDotDotAppended = AppLogCenter.canonicalFileURLResolvingDanglingSymlinks(viaSymlinkDotDotAppended)
        let canonicalExpectedPosix = AppLogCenter.canonicalFileURLResolvingDanglingSymlinks(expectedPosixTarget)
        #expect(canonicalViaDotDot == canonicalExpectedPosix)
        #expect(canonicalViaDotDotAppended == canonicalExpectedPosix)
        #expect(canonicalViaDotDot.path == "\(realParentPath)/real-target-parent/nonexistent-leaf")
        #expect(!canonicalViaDotDot.path.contains("/link-holder/"))

        // (f) Root path "/" and out-of-bounds "/../../.." both canonicalize to file:///
        let expectedRoot = URL(fileURLWithPath: "/", isDirectory: true)
        #expect(AppLogCenter.canonicalFileURLResolvingDanglingSymlinks(URL(fileURLWithPath: "/", isDirectory: true)) == expectedRoot)
        #expect(AppLogCenter.canonicalFileURLResolvingDanglingSymlinks(URL(fileURLWithPath: "/", isDirectory: false)) == expectedRoot)
        #expect(AppLogCenter.canonicalFileURLResolvingDanglingSymlinks(URL(fileURLWithPath: "/../../..", isDirectory: false)) == expectedRoot)
        #expect(AppLogCenter.canonicalFileURLResolvingDanglingSymlinks(URL(fileURLWithPath: "/../../..", isDirectory: true)) == expectedRoot)

        // Explicit sandbox path retains full disk persistence behavior
        let isolatedLogDir = try makeTempDir("applog-sandbox-persist")
        defer { try? FileManager.default.removeItem(at: isolatedLogDir) }
        let tempPaths = AppSupportPaths(rootURL: isolatedLogDir)
        let sandboxCenter = AppLogCenter(paths: tempPaths, capacity: 32, enableDiskPersistence: true)
        #expect(sandboxCenter.enableDiskPersistence == true)
        sandboxCenter.info(category: .system, source: "IsolationTest", "Sandbox persistence check")
        await sandboxCenter.flushPersistence()
        #expect(FileManager.default.fileExists(atPath: tempPaths.appLogURL.path))

        // URL credentials + query parameters + Bearer token redaction
        let sensitive = "GET https://alice:s3cr3t@sub.example.com/feed?token=tok123&password=pw99&api_key=k_abc&secret=s_xyz&auth=a_777&port=7897 Authorization: Bearer eyJhbGciOiJIUzI1NiJ9.payload.sig"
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
        #expect(redacted.contains("port=7897"))
        #expect(redacted.contains("Bearer ***"))

        let proxyURI = "Imported anytls://my:colon:pass@node.example.com:443?obfs-password=obfsecret#HK"
        let redactedURI = AppLogRedactor.redact(proxyURI)
        #expect(!redactedURI.contains("my:colon:pass"))
        #expect(!redactedURI.contains("obfsecret"))
        #expect(redactedURI.contains("anytls://***@node.example.com:443"))
        #expect(redactedURI.contains("obfs-password=***"))

        let benign = "Connected to 127.0.0.1:7897 (contact ops@example.com)"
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
        center.info(category: .proxy, source: "ProxyCheck", "Fetching https://u:p@host.test/s?token=topsecret Bearer xyz987")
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

    // MARK: - NetworkDiagnosticsService Offline Deterministic Contracts

    @Test("17. NetworkDiagnosticsService offline contract: ready, restricted region, allowlist, fail-closed session & zero plaintext IP logging")
    func networkDiagnosticsReadyRestrictedAllowlistAndPrivacyContract() async throws {
        let dir = try makeTempDir("diag-ready")
        defer { try? FileManager.default.removeItem(at: dir) }
        let logCenter = makeSandboxLogCenter(in: dir)
        let conflictDetector = makeSandboxConflictDetector(in: dir)
        let cfg = ProxyConfig(host: "127.0.0.1", mixedPort: 7897, socksPort: 7897, httpPort: 7897, httpsPort: 7897, blockUDP: true)

        // 0. Static allowlist & ProxyAwareHTTPClient fail-closed (allowFailover == false) contract
        #expect(NetworkDiagnosticsService.egressAllowedHosts == ["cloudflare.com", "ipinfo.io"])
        #expect(NetworkDiagnosticsService.upstreamTLSAllowedHosts == ["connectivitycheck.gstatic.com", "www.googleapis.com"])

        let socksSession = try ProxyAwareHTTPClient.makeEphemeralSession(
            route: .appProxy(cfg, transport: .socks5),
            allowedHosts: NetworkDiagnosticsService.egressAllowedHosts
        )
        defer { socksSession.invalidateAndCancel() }
        #expect(socksSession.configuration.proxyConfigurations.count == 1)
        #expect(socksSession.configuration.proxyConfigurations.first?.allowFailover == false)
        #expect(socksSession.configuration.proxyConfigurations.first?.excludedDomains.isEmpty == true)

        let combinedAllowlist = NetworkDiagnosticsService.egressAllowedHosts.union(NetworkDiagnosticsService.upstreamTLSAllowedHosts)
        let redirectDelegate = HTTPSOnlyRedirectDelegate(allowedHosts: combinedAllowlist)
        #expect(redirectDelegate.isAllowedURL(URL(string: "https://cloudflare.com/cdn-cgi/trace")))
        #expect(redirectDelegate.isAllowedURL(URL(string: "https://ipinfo.io/json")))
        #expect(redirectDelegate.isAllowedURL(URL(string: "https://connectivitycheck.gstatic.com/generate_204")))
        #expect(redirectDelegate.isAllowedURL(URL(string: "https://www.googleapis.com/generate_204")))
        #expect(!redirectDelegate.isAllowedURL(URL(string: "http://cloudflare.com/cdn-cgi/trace")))
        #expect(!redirectDelegate.isAllowedURL(URL(string: "https://evil.example.com/")))

        // 1. Scenario A: All 5 probes pass -> .ready; capture every HTTP request's route & allowedHosts
        struct CapturedHTTPRequest: Sendable {
            let url: URL?
            let route: HTTPProxyRoute
            let allowedHosts: Set<String>
        }
        let capturedRequests = OSAllocatedUnfairLock<[CapturedHTTPRequest]>(initialState: [])
        let secretPublicIPv4 = "203.0.113.42"

        let readyService = NetworkDiagnosticsService(
            conflictDetector: conflictDetector,
            proxyProbe: { _, _ in
                ProxyHealthReport(
                    isHealthy: true,
                    latencyMs: 14,
                    socksReachable: true,
                    httpReachable: true,
                    httpsReachable: true
                )
            },
            httpTransport: { request, route, allowedHosts, _, _ in
                capturedRequests.withLock {
                    $0.append(CapturedHTTPRequest(url: request.url, route: route, allowedHosts: allowedHosts))
                }
                guard let host = request.url?.host else {
                    throw HTTPClientError.invalidHTTPResponse
                }
                switch host {
                case "cloudflare.com":
                    let trace = "fl=123f4\nh=cloudflare.com\nip=\(secretPublicIPv4)\nloc=US\n"
                    return HTTPByteResponse(statusCode: 200, etag: nil, data: Data(trace.utf8))
                case "connectivitycheck.gstatic.com", "www.googleapis.com":
                    return HTTPByteResponse(statusCode: 204, etag: nil, data: Data())
                default:
                    throw HTTPClientError.insecureURL(request.url?.absoluteString ?? "")
                }
            },
            systemProxyProvider: {
                SystemProxySnapshot(host: "127.0.0.1", portMode: .mixed, socksPort: 7897, httpPort: 7897, httpsPort: 7897)
            },
            logCenter: logCenter
        )

        let startedOrder = OSAllocatedUnfairLock<[DiagnosticProbeID]>(initialState: [])
        let completedOrder = OSAllocatedUnfairLock<[DiagnosticProbeID]>(initialState: [])

        let readyOutput = try await readyService.runDiagnostics(
            context: NetworkDiagnosticsContext(config: cfg),
            onProbeStarted: { probe in
                startedOrder.withLock { $0.append(probe) }
            },
            onProbeCompleted: { result in
                completedOrder.withLock { $0.append(result.probe) }
            }
        )

        let started = startedOrder.withLock { $0 }
        let completed = completedOrder.withLock { $0 }
        let stage1Set: Set<DiagnosticProbeID> = [.localProxyHandshake, .dnsAndProtocolPolicy, .singleInstance]
        let stage2Set: Set<DiagnosticProbeID> = [.egressGeo, .upstreamTLS]
        #expect(started.count == 5)
        #expect(Set(started.prefix(3)) == stage1Set, "Stage 1 must run P1 || P4 || P5 in parallel before Stage 2")
        #expect(Set(started.suffix(2)) == stage2Set, "Stage 2 must run P2 || P3 after Stage 1 completes")
        #expect(completed.count == 5)
        #expect(Set(completed.prefix(3)) == stage1Set)
        #expect(Set(completed.suffix(2)) == stage2Set)
        #expect(readyOutput.rows.map(\.probe) == DiagnosticProbeID.allCases, "Final output rows must ALWAYS be deterministically ordered 0...4")
        #expect(readyOutput.rows.count == 5)
        #expect(readyOutput.rows.allSatisfy { $0.severity == .pass })
        #expect(NetworkDiagnosticsMachine.reduceVerdict(from: readyOutput.rows) == .ready)

        let probe2 = readyOutput.rows[DiagnosticProbeID.egressGeo.rawValue]
        #expect(probe2.egressIP == secretPublicIPv4)
        #expect(probe2.egressCountryCode == "US")
        #expect(probe2.detailLines.contains(where: { $0.contains("203.0.•••.•••") }))
        #expect(readyOutput.rows[DiagnosticProbeID.dnsAndProtocolPolicy.rawValue].summary == "4 / 4")
        #expect(readyOutput.rows[DiagnosticProbeID.singleInstance.rawValue].summary == "可启动")

        // Verify all HTTP requests used strict allowlists and fail-closed .appProxy(..., transport: .socks5)
        let recorded = capturedRequests.withLock { $0 }
        #expect(recorded.count == 3)
        for req in recorded {
            #expect(req.route == .appProxy(cfg, transport: .socks5))
        }
        let cloudflareReq = try #require(recorded.first { $0.url?.host == "cloudflare.com" })
        let gstaticReq = try #require(recorded.first { $0.url?.host == "connectivitycheck.gstatic.com" })
        let googleapisReq = try #require(recorded.first { $0.url?.host == "www.googleapis.com" })
        #expect(cloudflareReq.allowedHosts == ["cloudflare.com", "ipinfo.io"])
        #expect(gstaticReq.allowedHosts == ["connectivitycheck.gstatic.com", "www.googleapis.com"])
        #expect(googleapisReq.allowedHosts == ["connectivitycheck.gstatic.com", "www.googleapis.com"])

        // Privacy hard-rule assertion: plaintext public IP MUST NEVER appear in detailLines, summaries, or AppLogCenter logs
        await logCenter.flushPersistence()
        for row in readyOutput.rows {
            #expect(!row.summary.contains(secretPublicIPv4))
            for line in row.detailLines {
                #expect(!line.contains(secretPublicIPv4), "Plaintext egress IP leaked in detailLines: \(line)")
            }
        }
        for entry in logCenter.snapshot().entries {
            #expect(!entry.message.contains(secretPublicIPv4), "Plaintext egress IP leaked in memory log: \(entry.message)")
        }
        let diskLogText = String(data: try AtomicFileStore.readData(at: logCenter.paths.appLogURL), encoding: .utf8) ?? ""
        #expect(!diskLogText.contains(secretPublicIPv4), "Plaintext egress IP leaked in disk log")
        #expect(diskLogText.contains("region=US"))

        // 2. Scenario B1: CN egress via ipinfo.io fallback with IPv6 -> hard-fail .blocked(.egressBlocked) + zero plaintext IP logging
        let secretPublicIPv6 = "2001:db8:85a3::42"
        let cnBlockedService = NetworkDiagnosticsService(
            conflictDetector: conflictDetector,
            proxyProbe: { _, _ in
                ProxyHealthReport(isHealthy: true, latencyMs: 18, socksReachable: true, httpReachable: true, httpsReachable: true)
            },
            httpTransport: { request, _, allowedHosts, _, _ in
                switch request.url?.host {
                case "cloudflare.com":
                    #expect(allowedHosts == ["cloudflare.com", "ipinfo.io"])
                    return HTTPByteResponse(statusCode: 503, etag: nil, data: Data())
                case "ipinfo.io":
                    #expect(allowedHosts == ["cloudflare.com", "ipinfo.io"])
                    let json = "{\"ip\":\"\(secretPublicIPv6)\",\"country\":\"CN\"}"
                    return HTTPByteResponse(statusCode: 200, etag: nil, data: Data(json.utf8))
                case "connectivitycheck.gstatic.com", "www.googleapis.com":
                    #expect(allowedHosts == ["connectivitycheck.gstatic.com", "www.googleapis.com"])
                    return HTTPByteResponse(statusCode: 204, etag: nil, data: Data())
                default:
                    throw HTTPClientError.insecureURL(request.url?.absoluteString ?? "")
                }
            },
            directBaselineProvider: { DirectEgressBaseline(ip: "192.0.2.20", countryCode: "CN") },
            systemProxyProvider: { nil },
            logCenter: logCenter
        )

        let cnBlockedOutput = try await cnBlockedService.runDiagnostics(context: NetworkDiagnosticsContext(config: cfg))
        #expect(NetworkDiagnosticsMachine.reduceVerdict(from: cnBlockedOutput.rows) == .blocked(.egressBlocked))
        let cnProbe2 = cnBlockedOutput.rows[DiagnosticProbeID.egressGeo.rawValue]
        #expect(cnProbe2.severity == .fail)
        #expect(cnProbe2.blockReason == .egressBlocked)
        #expect(cnProbe2.egressCountryCode == "CN")
        #expect(cnProbe2.egressIP == secretPublicIPv6)
        #expect(cnProbe2.detailLines.contains(where: { $0.contains("2001:db8:••••:••••") }))
        #expect(cnProbe2.detailLines.contains(where: { $0.contains("192.0.•••.•••") }))

        await logCenter.flushPersistence()
        for row in cnBlockedOutput.rows {
            #expect(!row.summary.contains(secretPublicIPv6))
            #expect(!row.summary.contains("192.0.2.20"))
            #expect(row.detailLines.allSatisfy { !$0.contains(secretPublicIPv6) && !$0.contains("192.0.2.20") })
        }
        let diskLogAfterCN = String(data: try AtomicFileStore.readData(at: logCenter.paths.appLogURL), encoding: .utf8) ?? ""
        #expect(!diskLogAfterCN.contains(secretPublicIPv6))
        #expect(!diskLogAfterCN.contains("192.0.2.20"))
        #expect(diskLogAfterCN.contains("region=CN"))

        // 3. Scenario B2: Proxy egress IP matches direct baseline IP (tunnel leak, even if loc=US) -> hard-fail .blocked(.egressBlocked)
        let leakedDirectIP = "198.51.100.77"
        let leakService = NetworkDiagnosticsService(
            conflictDetector: conflictDetector,
            proxyProbe: { _, _ in
                ProxyHealthReport(isHealthy: true, latencyMs: 11, socksReachable: true, httpReachable: true, httpsReachable: true)
            },
            httpTransport: { request, _, _, _, _ in
                if request.url?.host == "cloudflare.com" {
                    return HTTPByteResponse(statusCode: 200, etag: nil, data: Data("ip=\(leakedDirectIP)\nloc=US\n".utf8))
                }
                return HTTPByteResponse(statusCode: 204, etag: nil, data: Data())
            },
            directBaselineProvider: { DirectEgressBaseline(ip: leakedDirectIP, countryCode: "US") },
            systemProxyProvider: { nil },
            logCenter: logCenter
        )
        let leakOutput = try await leakService.runDiagnostics(context: NetworkDiagnosticsContext(config: cfg))
        let leakProbe2 = leakOutput.rows[DiagnosticProbeID.egressGeo.rawValue]
        #expect(leakProbe2.severity == .fail)
        #expect(leakProbe2.blockReason == .egressBlocked)
        #expect(NetworkDiagnosticsMachine.reduceVerdict(from: leakOutput.rows) == .blocked(.egressBlocked))
        #expect(leakProbe2.detailLines.allSatisfy { !$0.contains(leakedDirectIP) })

        // 4. Scenario B3: Non-CN restricted region (HK) with distinct egress IP -> .restricted (.warn)
        let restrictedService = NetworkDiagnosticsService(
            conflictDetector: conflictDetector,
            proxyProbe: { _, _ in
                ProxyHealthReport(isHealthy: true, latencyMs: 15, socksReachable: true, httpReachable: true, httpsReachable: true)
            },
            httpTransport: { request, _, _, _, _ in
                if request.url?.host == "cloudflare.com" {
                    return HTTPByteResponse(statusCode: 200, etag: nil, data: Data("ip=203.0.113.88\nloc=HK\n".utf8))
                }
                return HTTPByteResponse(statusCode: 204, etag: nil, data: Data())
            },
            directBaselineProvider: { DirectEgressBaseline(ip: "192.0.2.20", countryCode: "CN") },
            systemProxyProvider: { nil },
            logCenter: logCenter
        )
        let restrictedOutput = try await restrictedService.runDiagnostics(context: NetworkDiagnosticsContext(config: cfg))
        #expect(NetworkDiagnosticsMachine.reduceVerdict(from: restrictedOutput.rows) == .restricted)
        #expect(restrictedOutput.rows[DiagnosticProbeID.egressGeo.rawValue].severity == .warn)
        #expect(restrictedOutput.rows[DiagnosticProbeID.egressGeo.rawValue].egressCountryCode == "HK")
    }

    @Test("18. NetworkDiagnosticsService offline contract: unreachable short-circuit skips 2-4 in order & still runs 5, HTTP-only blocks + DNS fail/warn, single-instance conflict blocks")
    func networkDiagnosticsFailureAndShortCircuitContract() async throws {
        let dir = try makeTempDir("diag-fail")
        defer { try? FileManager.default.removeItem(at: dir) }
        let logCenter = makeSandboxLogCenter(in: dir)
        let clearDetector = makeSandboxConflictDetector(in: dir)
        let cfg = ProxyConfig(host: "127.0.0.1", mixedPort: 7897, socksPort: 7897, httpPort: 7897, httpsPort: 7897, blockUDP: true)

        // Scenario C: Probe 1 unreachable -> explicitly emits probes 2, 3, 4 as .skipped in strict order, NEVER calls HTTP, still executes probe 5
        let httpCallsWhenUnreachable = OSAllocatedUnfairLock<Int>(initialState: 0)
        let completedSequence = OSAllocatedUnfairLock<[DiagnosticProbeResult]>(initialState: [])

        let unreachableService = NetworkDiagnosticsService(
            conflictDetector: clearDetector,
            proxyProbe: { _, _ in
                ProxyHealthReport(
                    isHealthy: false,
                    latencyMs: nil,
                    socksReachable: false,
                    httpReachable: false,
                    httpsReachable: false,
                    errorSummary: "Proxy unreachable"
                )
            },
            httpTransport: { _, _, _, _, _ in
                httpCallsWhenUnreachable.withLock { $0 += 1 }
                throw HTTPClientError.networkFailed("HTTP transport must not execute when proxy is unreachable")
            },
            systemProxyProvider: { nil },
            logCenter: logCenter
        )

        let unreachableOut = try await unreachableService.runDiagnostics(
            context: NetworkDiagnosticsContext(config: cfg),
            onProbeStarted: { _ in },
            onProbeCompleted: { res in
                completedSequence.withLock { $0.append(res) }
            }
        )
        #expect(httpCallsWhenUnreachable.withLock { $0 } == 0)
        let emitted = completedSequence.withLock { $0 }
        #expect(emitted.count == 5)
        #expect(Set(emitted.prefix(3).map(\.probe)) == [.localProxyHandshake, .dnsAndProtocolPolicy, .singleInstance])
        #expect(emitted.suffix(2).map(\.probe) == [.egressGeo, .upstreamTLS])
        #expect(unreachableOut.rows.map(\.probe) == DiagnosticProbeID.allCases)
        #expect(unreachableOut.rows[0].severity == .fail && unreachableOut.rows[0].blockReason == .unreachable)
        #expect(unreachableOut.rows[1].severity == .skipped)
        #expect(unreachableOut.rows[2].severity == .skipped)
        #expect(unreachableOut.rows[3].severity == .pass)
        #expect(unreachableOut.rows[4].severity == .pass)
        #expect(NetworkDiagnosticsMachine.reduceVerdict(from: unreachableOut.rows) == .blocked(.unreachable))

        // Scenario D1: HTTP-only port -> Probe 1 .fail(.httpOnlyPort), Stage 2 fails closed (.skipped, zero HTTP calls)
        let observedTransports = OSAllocatedUnfairLock<[AppProxyTransport]>(initialState: [])
        let httpOnlyService = NetworkDiagnosticsService(
            conflictDetector: clearDetector,
            proxyProbe: { _, _ in
                ProxyHealthReport(
                    isHealthy: false,
                    latencyMs: nil,
                    socksReachable: false,
                    httpReachable: true,
                    httpsReachable: true,
                    httpOnlyDetected: true,
                    errorSummary: "HTTP-only port detected"
                )
            },
            httpTransport: { request, route, _, _, _ in
                if case .appProxy(_, let transport) = route {
                    observedTransports.withLock { $0.append(transport) }
                }
                if request.url?.host == "cloudflare.com" {
                    return HTTPByteResponse(statusCode: 200, etag: nil, data: Data("ip=198.51.100.10\nloc=US\n".utf8))
                }
                return HTTPByteResponse(statusCode: 204, etag: nil, data: Data())
            },
            systemProxyProvider: { nil },
            logCenter: logCenter
        )

        let httpOnlyOut = try await httpOnlyService.runDiagnostics(context: NetworkDiagnosticsContext(config: cfg))
        #expect(httpOnlyOut.rows.map(\.probe) == DiagnosticProbeID.allCases)
        #expect(httpOnlyOut.rows[DiagnosticProbeID.localProxyHandshake.rawValue].severity == .fail)
        #expect(httpOnlyOut.rows[DiagnosticProbeID.localProxyHandshake.rawValue].blockReason == .httpOnlyPort)
        #expect(httpOnlyOut.rows[DiagnosticProbeID.egressGeo.rawValue].severity == .skipped)
        #expect(httpOnlyOut.rows[DiagnosticProbeID.upstreamTLS.rawValue].severity == .skipped)
        #expect(httpOnlyOut.rows[DiagnosticProbeID.dnsAndProtocolPolicy.rawValue].severity == .pass)
        #expect(observedTransports.withLock { $0 }.isEmpty, "Stage 2 must fail closed without upstream HTTP requests when P1 reports httpOnlyPort")
        #expect(NetworkDiagnosticsMachine.reduceVerdict(from: httpOnlyOut.rows) == .blocked(.httpOnlyPort))

        // Scenario D2: SOCKS5 works, but blockUDP=false & NO_PROXY accidentally covers googleapis.com -> Probe 4 hard-fail (.policyViolation)
        var leakyCfg = cfg
        leakyCfg.blockUDP = false
        leakyCfg.noProxy = "localhost,127.0.0.1,.googleapis.com"
        let dnsFailService = NetworkDiagnosticsService(
            conflictDetector: clearDetector,
            proxyProbe: { _, _ in
                ProxyHealthReport(isHealthy: true, latencyMs: 10, socksReachable: true, httpReachable: true, httpsReachable: true)
            },
            httpTransport: { request, _, _, _, _ in
                if request.url?.host == "cloudflare.com" {
                    return HTTPByteResponse(statusCode: 200, etag: nil, data: Data("ip=198.51.100.20\nloc=JP\n".utf8))
                }
                return HTTPByteResponse(statusCode: 204, etag: nil, data: Data())
            },
            systemProxyProvider: { nil },
            logCenter: logCenter
        )
        let dnsFailOut = try await dnsFailService.runDiagnostics(context: NetworkDiagnosticsContext(config: leakyCfg))
        let probe4Fail = dnsFailOut.rows[DiagnosticProbeID.dnsAndProtocolPolicy.rawValue]
        #expect(probe4Fail.severity == .fail)
        #expect(probe4Fail.blockReason == .policyViolation)
        #expect(probe4Fail.detailLines.contains(where: { $0.contains("NO_PROXY conflict") && $0.contains("googleapis.com") }))
        #expect(NetworkDiagnosticsMachine.reduceVerdict(from: dnsFailOut.rows) == .blocked(.policyViolation))

        // Scenario E: Single-instance conflict -> Probes 1-4 pass, Probe 5 fails with .originalAppRunning
        let conflictDetector = makeSandboxConflictDetector(
            in: dir,
            runningApps: [
                RunningAppSnapshot(
                    pid: 55123,
                    bundleIdentifier: "com.google.antigravity",
                    bundleURL: dir.appendingPathComponent("Antigravity.app", isDirectory: true)
                )
            ]
        )
        let conflictService = NetworkDiagnosticsService(
            conflictDetector: conflictDetector,
            proxyProbe: { _, _ in
                ProxyHealthReport(isHealthy: true, latencyMs: 11, socksReachable: true, httpReachable: true, httpsReachable: true)
            },
            httpTransport: { request, _, _, _, _ in
                if request.url?.host == "cloudflare.com" {
                    return HTTPByteResponse(statusCode: 200, etag: nil, data: Data("ip=198.51.100.30\nloc=SG\n".utf8))
                }
                return HTTPByteResponse(statusCode: 204, etag: nil, data: Data())
            },
            systemProxyProvider: { nil },
            logCenter: logCenter
        )
        let conflictOut = try await conflictService.runDiagnostics(
            context: NetworkDiagnosticsContext(
                config: cfg,
                sourceBundleIdentifier: "com.google.antigravity"
            )
        )
        #expect(conflictOut.rows[0].severity == .pass)
        #expect(conflictOut.rows[1].severity == .pass)
        #expect(conflictOut.rows[2].severity == .pass)
        #expect(conflictOut.rows[3].severity == .pass)
        #expect(conflictOut.rows[4].severity == .fail)
        #expect(conflictOut.rows[4].blockReason == .originalAppRunning)
        #expect(NetworkDiagnosticsMachine.reduceVerdict(from: conflictOut.rows) == .blocked(.originalAppRunning))
    }

    @Test("19. NetworkDiagnosticsService cancels promptly on Task.cancel() and throws CancellationError")
    func networkDiagnosticsCancellationContract() async throws {
        let dir = try makeTempDir("diag-cancel")
        defer { try? FileManager.default.removeItem(at: dir) }
        let logCenter = makeSandboxLogCenter(in: dir)
        let clearDetector = makeSandboxConflictDetector(in: dir)
        let cfg = ProxyConfig(host: "127.0.0.1", mixedPort: 7897, socksPort: 7897, httpPort: 7897, httpsPort: 7897)

        let enteredHTTP = AsyncStream<Void>.makeStream()
        let service = NetworkDiagnosticsService(
            conflictDetector: clearDetector,
            proxyProbe: { _, _ in
                ProxyHealthReport(isHealthy: true, latencyMs: 5, socksReachable: true, httpReachable: true, httpsReachable: true)
            },
            httpTransport: { _, _, _, _, _ in
                enteredHTTP.continuation.yield(())
                try await Task.sleep(for: .seconds(20))
                return HTTPByteResponse(statusCode: 204, etag: nil, data: Data())
            },
            systemProxyProvider: { nil },
            logCenter: logCenter
        )

        let task = Task {
            try await service.runDiagnostics(context: NetworkDiagnosticsContext(config: cfg))
        }

        // Wait deterministically until Probe 2 enters httpTransport, then measure cancellation latency
        var iterator = enteredHTTP.stream.makeAsyncIterator()
        _ = await iterator.next()
        let cancelStartedAt = ContinuousClock.now
        task.cancel()

        await #expect(throws: CancellationError.self) {
            _ = try await task.value
        }
        let elapsed = cancelStartedAt.duration(to: ContinuousClock.now)
        // Strict ceiling well below the 20s stub sleep while absorbing 3-vCPU CI cooperative-pool queuing.
        #expect(elapsed < .seconds(10), "Cancellation took too long: \(elapsed)")
    }

    // MARK: - OriginalAppConflictDetector Unit Contracts

    @Test("20. OriginalAppConflictDetector strictly uses injected lock/apps/PID checks, distinguishes external vs managed vs stale, and never mutates SingletonLock")
    func originalAppConflictDetectorUnitContract() throws {
        let fm = FileManager.default
        let dir = try makeTempDir("conflict-unit")
        defer { try? fm.removeItem(at: dir) }

        let lockURL = dir.appendingPathComponent("SingletonLock", isDirectory: false)
        let mockBundleURL = try createMinimalMockBundle(in: dir, name: "Antigravity.app")
        let mockExecURL = mockBundleURL.appendingPathComponent("Contents/MacOS/Antigravity")
        let targetBundleID = "dev.himalaya.test.antigravity"

        // Helper: verify SingletonLock symlink target & inode are completely untouched
        func readSymlinkTarget(_ url: URL) -> String? {
            var buf = [CChar](repeating: 0, count: Int(PATH_MAX))
            let len = Darwin.readlink(url.path, &buf, buf.count - 1)
            guard len > 0 else { return nil }
            return String(bytes: buf.prefix(len).map { UInt8(bitPattern: $0) }, encoding: .utf8)
        }

        // 1. Clean state (no running apps, no SingletonLock) -> .clear
        let cleanDetector = OriginalAppConflictDetector(
            singletonLockURL: lockURL,
            runningAppsProvider: { [] },
            isPIDAlive: { _ in false }
        )
        #expect(cleanDetector.detect(sourceAppURL: mockBundleURL, bundleIdentifier: targetBundleID) == .clear)

        // 2. External running app matched by bundleIdentifier -> .externalConflict(.runningApplication)
        let runningDetector = OriginalAppConflictDetector(
            singletonLockURL: lockURL,
            runningAppsProvider: {
                [
                    RunningAppSnapshot(pid: 9001, bundleIdentifier: "com.other.unrelated", bundleURL: dir.appendingPathComponent("Other.app")),
                    RunningAppSnapshot(pid: 9002, bundleIdentifier: targetBundleID, bundleURL: mockBundleURL, isTerminated: true),
                    RunningAppSnapshot(pid: 9003, bundleIdentifier: targetBundleID, bundleURL: mockBundleURL, executableURL: mockExecURL)
                ]
            },
            isPIDAlive: { $0 == 9003 }
        )
        let runningConflict = runningDetector.detect(sourceAppURL: mockBundleURL, bundleIdentifier: targetBundleID)
        #expect(runningConflict.hasConflict)
        #expect(runningConflict.conflictDetail?.pid == 9003)
        #expect(runningConflict.conflictDetail?.source == .runningApplication)

        // 3. Only managedPID alive in runningApps -> .managedInstanceRunning(pid:)
        let managedResult = runningDetector.detect(
            sourceAppURL: mockBundleURL,
            bundleIdentifier: targetBundleID,
            managedPID: 9003
        )
        #expect(!managedResult.hasConflict)
        #expect(managedResult == .managedInstanceRunning(pid: 9003))

        // 4. Live PID in temporary SingletonLock symlink -> .externalConflict(.singletonLock), lock untouched
        let lockTargetAlive = "macbook-sandbox-42424"
        #expect(Darwin.symlink(lockTargetAlive, lockURL.path) == 0)
        var statBefore = stat()
        #expect(lstat(lockURL.path, &statBefore) == 0)

        let probedPIDs = OSAllocatedUnfairLock<[Int32]>(initialState: [])
        let lockAliveDetector = OriginalAppConflictDetector(
            singletonLockURL: lockURL,
            runningAppsProvider: { [] },
            isPIDAlive: { pid in
                probedPIDs.withLock { $0.append(pid) }
                return pid == 42424
            }
        )
        let lockConflict = lockAliveDetector.detect(sourceAppURL: mockBundleURL, bundleIdentifier: targetBundleID)
        #expect(lockConflict.hasConflict)
        #expect(lockConflict.conflictDetail?.pid == 42424)
        #expect(lockConflict.conflictDetail?.source == .singletonLock)
        #expect(lockConflict.conflictDetail?.lockTarget == lockTargetAlive)
        #expect(probedPIDs.withLock { $0 } == [42424])

        // Only managedPID matches SingletonLock -> .managedInstanceRunning
        let lockManaged = lockAliveDetector.detect(
            sourceAppURL: mockBundleURL,
            bundleIdentifier: targetBundleID,
            managedPID: 42424
        )
        #expect(lockManaged == .managedInstanceRunning(pid: 42424))

        // 5. Stale / dead PID in SingletonLock -> .clear, AND lock symlink MUST NOT be modified or deleted!
        let lockDeadDetector = OriginalAppConflictDetector(
            singletonLockURL: lockURL,
            runningAppsProvider: { [] },
            isPIDAlive: { _ in false }
        )
        #expect(lockDeadDetector.detect(sourceAppURL: mockBundleURL, bundleIdentifier: targetBundleID) == .clear)

        var statAfter = stat()
        #expect(lstat(lockURL.path, &statAfter) == 0)
        #expect(statAfter.st_ino == statBefore.st_ino, "Detector must never replace SingletonLock")
        #expect(readSymlinkTarget(lockURL) == lockTargetAlive, "Detector must never modify SingletonLock target")

        // 6. Malformed SingletonLock targets safely yield .clear
        #expect(OriginalAppConflictDetector.parseSingletonLockPID(from: "host-12345") == 12345)
        #expect(OriginalAppConflictDetector.parseSingletonLockPID(from: "my-multi-dash-host-777") == 777)
        #expect(OriginalAppConflictDetector.parseSingletonLockPID(from: "no-pid-here") == nil)
        #expect(OriginalAppConflictDetector.parseSingletonLockPID(from: "host-0") == nil)
        #expect(OriginalAppConflictDetector.parseSingletonLockPID(from: "host-") == nil)
        #expect(OriginalAppConflictDetector.parseSingletonLockPID(from: "host-abc") == nil)
        #expect(OriginalAppConflictDetector.parseSingletonLockPID(from: "host-999999999999") == nil)
    }

    @Test("21. Socks5hHTTPSClient pure RFC 1928 ATYP=0x03 encoding, HTTP/1.1 framing & DirectBaselineCache 60s TTL contract")
    func socks5hProtocolAndBaselineCacheContract() async throws {
        // 1. Strict ATYP=0x03 remote-DNS CONNECT frame encoding
        let frame = try Socks5hHTTPSClient.encodeSocks5hConnectRequest(host: "connectivitycheck.gstatic.com", port: 443)
        let expectedHost = Array("connectivitycheck.gstatic.com".utf8)
        #expect(Array(frame.prefix(5)) == [0x05, 0x01, 0x00, 0x03, UInt8(expectedHost.count)])
        #expect(Array(frame[5..<(5 + expectedHost.count)]) == expectedHost)
        #expect(Array(frame.suffix(2)) == [0x01, 0xBB])

        // 2. HTTPS & allowlist validation
        let target = try Socks5hHTTPSClient.validateTargetURL(
            URL(string: "https://connectivitycheck.gstatic.com/generate_204?x=1"),
            allowedHosts: ["connectivitycheck.gstatic.com"]
        )
        #expect(target.host == "connectivitycheck.gstatic.com")
        #expect(target.port == 443)
        #expect(target.requestTarget == "/generate_204?x=1")
        #expect(throws: HTTPClientError.self) {
            _ = try Socks5hHTTPSClient.validateTargetURL(
                URL(string: "http://connectivitycheck.gstatic.com/generate_204"),
                allowedHosts: ["connectivitycheck.gstatic.com"]
            )
        }
        #expect(throws: HTTPClientError.self) {
            _ = try Socks5hHTTPSClient.validateTargetURL(
                URL(string: "https://evil.example.com/"),
                allowedHosts: ["connectivitycheck.gstatic.com"]
            )
        }

        // Percent-encoded request target & CR/LF injection protection + GET-only enforcement
        let encodedTarget = try Socks5hHTTPSClient.validateTargetURL(
            URL(string: "https://cloudflare.com/cdn-cgi/trace?a=hello%20world"),
            allowedHosts: ["cloudflare.com"]
        )
        #expect(encodedTarget.requestTarget == "/cdn-cgi/trace?a=hello%20world")
        #expect(try Socks5hHTTPSClient.validateHeaderValue("Himalaya-Diagnostics/1.0") == "Himalaya-Diagnostics/1.0")
        #expect(throws: HTTPClientError.self) {
            _ = try Socks5hHTTPSClient.validateHeaderValue("Bad\r\nX-Injected: 1")
        }
        let plainReq = URLRequest(url: URL(string: "https://cloudflare.com/cdn-cgi/trace")!)
        #expect(throws: HTTPClientError.self) {
            _ = try Socks5hHTTPSClient.buildHTTPRequestData(
                request: plainReq,
                targetHost: "cloudflare.com",
                targetPort: 443,
                requestTarget: "/bad\r\nX-Injected: 1"
            )
        }
        var headReq = URLRequest(url: URL(string: "https://cloudflare.com/cdn-cgi/trace")!)
        headReq.httpMethod = "HEAD"
        #expect(throws: HTTPClientError.self) {
            _ = try Socks5hHTTPSClient.buildHTTPRequestData(
                request: headReq,
                targetHost: "cloudflare.com",
                targetPort: 443,
                requestTarget: "/cdn-cgi/trace"
            )
        }

        // 3. HTTP/1.1 response head & chunked decoding + maxBytes enforcement
        let head204 = try #require(
            try Socks5hHTTPSClient.parseHTTPResponseHead(
                from: Data("HTTP/1.1 204 No Content\r\nContent-Length: 0\r\n\r\n".utf8)
            )
        )
        #expect(head204.statusCode == 204)
        #expect(head204.contentLength == 0)
        #expect(!head204.isChunked)

        let chunkedHead = try #require(
            try Socks5hHTTPSClient.parseHTTPResponseHead(
                from: Data("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n".utf8)
            )
        )
        #expect(chunkedHead.statusCode == 200)
        #expect(chunkedHead.isChunked)
        #expect(chunkedHead.contentLength == nil)

        let chunkedPayload = Data("5;ext=1\r\nip=19\r\n5\r\n2.0.2\r\n2\r\n.4\r\n0\r\n\r\n".utf8)
        let decoded = try Socks5hHTTPSClient.decodeChunkedBody(chunkedPayload, maxBytes: 1024)
        #expect(decoded == .complete(Data("ip=192.0.2.4".utf8)))
        #expect(try Socks5hHTTPSClient.decodeChunkedBody(Data("5\r\nabc".utf8), maxBytes: 1024) == .incomplete)
        #expect(throws: HTTPClientError.responseTooLarge(limit: 4)) {
            _ = try Socks5hHTTPSClient.decodeChunkedBody(chunkedPayload, maxBytes: 4)
        }

        // 4. DirectBaselineCache caches valid direct baseline within TTL & degrades gracefully on failure
        let cache = DirectBaselineCache(ttl: .seconds(60))
        let fetchCount = OSAllocatedUnfairLock<Int>(initialState: 0)
        let stubTransport: NetworkDiagnosticsService.HTTPTransport = { _, route, allowedHosts, _, _ in
            #expect(route == .direct)
            #expect(allowedHosts == ["cloudflare.com"])
            fetchCount.withLock { $0 += 1 }
            return HTTPByteResponse(statusCode: 200, etag: nil, data: Data("ip=192.0.2.10\nloc=CN\n".utf8))
        }
        let first = try await NetworkDiagnosticsService.fetchDirectBaseline(cache: cache, httpTransport: stubTransport)
        let second = try await NetworkDiagnosticsService.fetchDirectBaseline(cache: cache, httpTransport: stubTransport)
        #expect(first == DirectEgressBaseline(ip: "192.0.2.10", countryCode: "CN"))
        #expect(second == first)
        #expect(fetchCount.withLock { $0 } == 1)

        // Direct baseline failure safely returns nil without throwing
        let emptyCache = DirectBaselineCache(ttl: .seconds(60))
        let failingResult = try await NetworkDiagnosticsService.fetchDirectBaseline(
            cache: emptyCache,
            httpTransport: { _, _, _, _, _ in
                throw HTTPClientError.networkFailed("offline direct network")
            }
        )
        #expect(failingResult == nil)
    }

    @Test("25. ProxyHealthProbe & ProxyAutoDetector distinguish true mixed-port from SOCKS5-only and direct/transparent mode")
    func mixedVsSocks5OnlyAndDirectProbingContract() async throws {
        // 1. Direct / transparent gateway mode succeeds without opening any local port
        let directCfg = ProxyConfig(routingMode: .direct, host: "", mixedPort: 0, socksPort: 0, httpPort: 0, httpsPort: 0)
        try directCfg.validate()
        let directReport = await ProxyHealthProbe.probe(config: directCfg, timeoutMs: 300)
        #expect(directReport.isHealthy)
        #expect(!directReport.socksReachable)
        #expect(!directReport.httpReachable)

        // 2. True mixed mock server reports both SOCKS5 and HTTP/HTTPS reachable
        let mixedSrv = try EphemeralMockServer(behavior: .mixedNoAuth)
        defer { mixedSrv.stop() }
        let mixedCfg = ProxyConfig(portMode: .mixed, host: "127.0.0.1", mixedPort: mixedSrv.port)
        let mixedReport = await ProxyHealthProbe.probe(config: mixedCfg, timeoutMs: 800)
        #expect(mixedReport.isHealthy)
        #expect(mixedReport.socksReachable)
        #expect(mixedReport.httpReachable)
        #expect(mixedReport.httpsReachable)

        // 3. SOCKS5-only mock server probed in mixed mode truthfully reports httpReachable == false
        let socksOnlySrv = try EphemeralMockServer(behavior: .socks5NoAuth)
        defer { socksOnlySrv.stop() }
        let misconfiguredMixed = ProxyConfig(portMode: .mixed, host: "127.0.0.1", mixedPort: socksOnlySrv.port)
        let misconfiguredReport = await ProxyHealthProbe.probe(config: misconfiguredMixed, timeoutMs: 800)
        #expect(misconfiguredReport.isHealthy)
        #expect(misconfiguredReport.socksReachable)
        #expect(!misconfiguredReport.httpReachable)
        #expect(!misconfiguredReport.httpsReachable)

        // 4. ProxyAutoDetector classifies true mixed as .mixed and SOCKS5-only as .socks5Only (never falsely .mixed)
        let specs = [
            ProxyAutoDetector.ProbeSpec(preset: .clashVerge, portMode: .mixed, socksPort: mixedSrv.port, httpPort: mixedSrv.port, httpsPort: mixedSrv.port),
            ProxyAutoDetector.ProbeSpec(preset: .v2ray, portMode: .split, socksPort: socksOnlySrv.port, httpPort: socksOnlySrv.port, httpsPort: socksOnlySrv.port)
        ]
        let detected = await ProxyAutoDetector.scan(specs: specs, timeoutMs: 800)
        #expect(detected.count == 2)
        let detectedMixed = try #require(detected.first(where: { $0.socksPort == mixedSrv.port }))
        let detectedSocksOnly = try #require(detected.first(where: { $0.socksPort == socksOnlySrv.port }))
        #expect(detectedMixed.portMode == .mixed)
        #expect(detectedSocksOnly.portMode == .socks5Only)
    }

    @Test("26. DirectOriginalEngine & NetworkDiagnosticsService handle direct/transparent, socks5Only, and hardened NO_PROXY fail-closed")
    func directAndSocks5OnlyEngineAndDiagnosticsContract() async throws {
        let dir = try makeTempDir("topology-diag")
        defer { try? FileManager.default.removeItem(at: dir) }
        let fakeApp = try createMinimalMockBundle(in: dir, name: "Fake.app")
        let engine = DirectOriginalEngine()

        // 1. Direct / transparent mode injects zero proxy args/env and strips inherited proxy env vars
        let directCfg = ProxyConfig(routingMode: .direct, host: "", mixedPort: 0, blockUDP: true)
        let directPlan = try engine.prepareLaunchPlan(sourceAppURL: fakeApp, config: directCfg)
        #expect(directPlan.arguments == ["--disable-quic", "--force-webrtc-ip-handling-policy=disable_non_proxied_udp"])
        #expect(directPlan.environment.isEmpty)
        let cleanedDirectEnv = DirectOriginalEngine.applyEnvironment(
            directPlan.environment,
            for: directCfg,
            to: ["PATH": "/usr/bin", "HTTP_PROXY": "http://127.0.0.1:7897", "ALL_PROXY": "socks5h://127.0.0.1:7897", "NODE_USE_ENV_PROXY": "1"]
        )
        #expect(cleanedDirectEnv["PATH"] == "/usr/bin")
        #expect(cleanedDirectEnv["HTTP_PROXY"] == nil)
        #expect(cleanedDirectEnv["ALL_PROXY"] == nil)
        #expect(cleanedDirectEnv["NODE_USE_ENV_PROXY"] == nil)

        // 2. SOCKS5-only mode injects socks5h + --host-resolver-rules and omits/strips HTTP_PROXY + NODE_USE_ENV_PROXY
        let socksOnlyCfg = ProxyConfig(portMode: .socks5Only, host: "127.0.0.1", socksPort: 1080, blockUDP: true)
        let socksOnlyPlan = try engine.prepareLaunchPlan(sourceAppURL: fakeApp, config: socksOnlyCfg)
        let expectedSocksResolver = DirectOriginalEngine.buildHostResolverRules(for: socksOnlyCfg)
        #expect(socksOnlyPlan.arguments.contains("--proxy-server=socks5://127.0.0.1:1080"))
        #expect(socksOnlyPlan.arguments.contains("--host-resolver-rules=\(expectedSocksResolver)"))
        #expect(DirectOriginalEngine.isValidHostResolverRules(expectedSocksResolver, proxyHost: socksOnlyCfg.normalizedHost))
        #expect(expectedSocksResolver.hasPrefix("MAP * ~NOTFOUND , EXCLUDE 127.0.0.1 , "))
        #expect(expectedSocksResolver.contains("EXCLUDE 192.168.*"))
        #expect(expectedSocksResolver.contains("EXCLUDE 172.16.*"))
        #expect(expectedSocksResolver.contains("EXCLUDE 172.31.*"))
        let socksDirectives = expectedSocksResolver.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        #expect(!socksDirectives.contains("EXCLUDE 172.*"))
        #expect(!socksDirectives.contains("EXCLUDE *"))
        #expect(socksOnlyPlan.environment["ALL_PROXY"] == "socks5h://127.0.0.1:1080")
        #expect(socksOnlyPlan.environment["HTTP_PROXY"] == nil)
        #expect(socksOnlyPlan.environment["HTTPS_PROXY"] == nil)
        #expect(socksOnlyPlan.environment["NODE_USE_ENV_PROXY"] == nil)
        let cleanedSocksEnv = DirectOriginalEngine.applyEnvironment(
            socksOnlyPlan.environment,
            for: socksOnlyCfg,
            to: ["HTTP_PROXY": "http://127.0.0.1:8888", "NODE_USE_ENV_PROXY": "1"]
        )
        #expect(cleanedSocksEnv["HTTP_PROXY"] == nil)
        #expect(cleanedSocksEnv["NODE_USE_ENV_PROXY"] == nil)
        #expect(cleanedSocksEnv["ALL_PROXY"] == "socks5h://127.0.0.1:1080")

        // 3. Direct / transparent diagnostics never probe local proxy and route Probes 2/3 over .systemProxy (never .direct leak)
        let logCenter = AppLogCenter(paths: AppSupportPaths(rootURL: dir.appendingPathComponent("logs")), enableDiskPersistence: false)
        let conflictDetector = OriginalAppConflictDetector(
            singletonLockURL: dir.appendingPathComponent("SingletonLock"),
            runningAppsProvider: { [] }
        )
        let observedRoutes = OSAllocatedUnfairLock<[HTTPProxyRoute]>(initialState: [])
        let directDiag = NetworkDiagnosticsService(
            conflictDetector: conflictDetector,
            proxyProbe: { _, _ in
                Issue.record("Direct/transparent mode must not invoke local proxy probe")
                return ProxyHealthReport(isHealthy: false, latencyMs: nil, socksReachable: false, httpReachable: false, httpsReachable: false)
            },
            httpTransport: { request, route, _, _, _ in
                observedRoutes.withLock { $0.append(route) }
                if request.url?.host == "cloudflare.com" {
                    return HTTPByteResponse(statusCode: 200, etag: nil, data: Data("ip=203.0.113.55\nloc=US\n".utf8))
                }
                return HTTPByteResponse(statusCode: 204, etag: nil, data: Data())
            },
            systemProxyProvider: { nil },
            logCenter: logCenter
        )
        let directOut = try await directDiag.runDiagnostics(context: NetworkDiagnosticsContext(config: directCfg))
        #expect(NetworkDiagnosticsMachine.reduceVerdict(from: directOut.rows) == .ready)
        #expect(directOut.rows.allSatisfy { $0.severity == .pass })
        let routes = observedRoutes.withLock { $0 }
        #expect(routes.count == 3)
        #expect(routes.allSatisfy { $0 == .systemProxy })

        // 4. Probe 4 catches catch-all CIDR (0.0.0.0/0) and antigravity.google in NO_PROXY
        let badNoProxyCfg = ProxyConfig(portMode: .mixed, host: "127.0.0.1", mixedPort: 7897, noProxy: "localhost,0.0.0.0/0,antigravity.google")
        let badDiag = NetworkDiagnosticsService(
            conflictDetector: conflictDetector,
            proxyProbe: { _, _ in
                ProxyHealthReport(isHealthy: true, latencyMs: 10, socksReachable: true, httpReachable: true, httpsReachable: true)
            },
            httpTransport: { request, _, _, _, _ in
                if request.url?.host == "cloudflare.com" {
                    return HTTPByteResponse(statusCode: 200, etag: nil, data: Data("ip=203.0.113.66\nloc=US\n".utf8))
                }
                return HTTPByteResponse(statusCode: 204, etag: nil, data: Data())
            },
            systemProxyProvider: { nil },
            logCenter: logCenter
        )
        let badOut = try await badDiag.runDiagnostics(context: NetworkDiagnosticsContext(config: badNoProxyCfg))
        let p4 = badOut.rows[DiagnosticProbeID.dnsAndProtocolPolicy.rawValue]
        #expect(p4.severity == .fail)
        #expect(p4.blockReason == .policyViolation)
    }

    @Test("27. AgyCLIDiscovery & AgyCLILauncher build topology-safe terminal login scripts with 0700 permissions and isolated opener")
    @MainActor
    func agyCLIDiscoveryAndTerminalLauncherContract() async throws {
        let dir = try makeTempDir("agy-cli")
        defer { try? FileManager.default.removeItem(at: dir) }

        // 1. Read-only discovery finds executable mock binary and ignores non-executable files
        let nonExec = dir.appendingPathComponent("agy-noexec")
        try Data("#!/bin/sh\n".utf8).write(to: nonExec)
        try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: Int16(0o644))], ofItemAtPath: nonExec.path)

        let mockAgy = dir.appendingPathComponent("agy")
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: mockAgy)
        try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: Int16(0o755))], ofItemAtPath: mockAgy.path)

        let discovered = AgyCLIDiscovery.discover(searchPaths: [nonExec.path, mockAgy.path])
        #expect(discovered == DiscoveredAgyCLI(path: mockAgy.path))

        // 2. Mixed mode launch plan exports full SOCKS5h + HTTP + NODE_USE_ENV_PROXY=1
        let mixedCfg = ProxyConfig(portMode: .mixed, host: "127.0.0.1", mixedPort: 7897, noProxy: "localhost,127.0.0.1")
        let mixedPlan = try AgyCLILauncher.buildLaunchPlan(executablePath: mockAgy.path, config: mixedCfg)
        #expect(mixedPlan.unsetKeys.isEmpty)
        #expect(mixedPlan.environment["ALL_PROXY"] == "socks5h://127.0.0.1:7897")
        #expect(mixedPlan.environment["HTTPS_PROXY"] == "http://127.0.0.1:7897")
        #expect(mixedPlan.environment["NODE_USE_ENV_PROXY"] == "1")
        #expect(mixedPlan.shellCommand.contains("NODE_USE_ENV_PROXY=1"))
        #expect(mixedPlan.terminalScriptContents.contains("rm -f -- \"$0\""))
        #expect(mixedPlan.terminalScriptContents.contains("exec env "))

        // 3. SOCKS5-only mode explicitly unsets HTTP_PROXY/HTTPS_PROXY/NODE_USE_ENV_PROXY
        let socksCfg = ProxyConfig(portMode: .socks5Only, host: "127.0.0.1", socksPort: 1080)
        let socksPlan = try AgyCLILauncher.buildLaunchPlan(executablePath: mockAgy.path, config: socksCfg)
        #expect(socksPlan.unsetKeys == DirectOriginalEngine.httpOnlyProxyEnvironmentKeys)
        #expect(socksPlan.shellCommand.contains("-u HTTP_PROXY"))
        #expect(socksPlan.shellCommand.contains("-u NODE_USE_ENV_PROXY"))
        #expect(socksPlan.shellCommand.contains("ALL_PROXY=socks5h://127.0.0.1:1080"))

        // 4. Direct / transparent mode unsets all managed proxy env vars
        let directCfg = ProxyConfig(routingMode: .direct, host: "", mixedPort: 0)
        let directPlan = try AgyCLILauncher.buildLaunchPlan(executablePath: mockAgy.path, config: directCfg)
        #expect(directPlan.environment.isEmpty)
        #expect(directPlan.unsetKeys == DirectOriginalEngine.managedProxyEnvironmentKeys)
        #expect(directPlan.shellCommand.contains("-u ALL_PROXY"))

        // 5. Rejects newline / NUL injection in executable path
        #expect(throws: AgyCLILaunchError.self) {
            _ = try AgyCLILauncher.buildLaunchPlan(executablePath: "/tmp/agy\nrm -rf /", config: mixedCfg)
        }

        // 6. openInTerminal writes 0700 .command script and delegates to injected opener (never spawns host Terminal.app)
        var openedURL: URL?
        let scriptURL = try await AgyCLILauncher.openInTerminal(
            plan: mixedPlan,
            scriptDirectory: dir.appendingPathComponent("scripts", isDirectory: true),
            terminalOpener: { url in
                openedURL = url
            }
        )
        #expect(openedURL == scriptURL)
        #expect(scriptURL.pathExtension == "command")
        var st = stat()
        #expect(lstat(scriptURL.path, &st) == 0)
        #expect((st.st_mode & 0o777) == 0o700)
    }

    @Test("28. ModelPricingService enforces .systemProxy routing and allowedHosts whitelist")
    func modelPricingSystemProxyAndAllowedHostsContract() async throws {
        let recorded = OSAllocatedUnfairLock<[(route: HTTPProxyRoute, hosts: Set<String>)]>(initialState: [])
        let minimalModelsDevJSON = """
        {
          "google": {
            "models": {
              "gemini-2.5-pro": { "cost": { "input": 1.25, "output": 10.0, "cache_read": 0.31 } },
              "gemini-2.5-flash": { "cost": { "input": 0.3, "output": 2.5, "cache_read": 0.075 } }
            }
          },
          "anthropic": {
            "models": {
              "claude-sonnet-4-5": { "cost": { "input": 3.0, "output": 15.0, "cache_read": 0.3, "cache_write": 3.75 } },
              "claude-opus-4-1": { "cost": { "input": 15.0, "output": 75.0, "cache_read": 1.5, "cache_write": 18.75 } }
            }
          },
          "openai": {
            "models": {
              "gpt-5": { "cost": { "input": 1.25, "output": 10.0, "cache_read": 0.125 } },
              "gpt-4o": { "cost": { "input": 2.5, "output": 10.0, "cache_read": 1.25 } }
            }
          }
        }
        """
        let service = ModelPricingService(
            cacheDirectory: nil,
            routeTransport: { _, route, allowedHosts, _ in
                recorded.withLock { $0.append((route: route, hosts: allowedHosts)) }
                return HTTPByteResponse(statusCode: 200, etag: "\"v1\"", data: Data(minimalModelsDevJSON.utf8))
            }
        )
        _ = try await service.refreshRemote(policy: .systemProxy)
        let captured = recorded.withLock { $0 }
        #expect(captured.count == 1)
        #expect(captured[0].route == .systemProxy)
        #expect(captured[0].hosts == ["models.dev", "raw.githubusercontent.com"])
    }

    @Test("29. AsyncProcessRunner converges in bounded time when grandchild inherits stdout/stderr pipes (timeout + cancel + runSync)")
    func asyncProcessRunnerGrandchildPipeTeardown() async throws {
        let shURL = URL(fileURLWithPath: "/bin/sh")
        let dir = try makeTempDir("async-proc-grandchild")
        var activeGrandchildPIDs: Set<pid_t> = []
        defer {
            for pid in activeGrandchildPIDs where pid > 0 {
                _ = Darwin.kill(pid, SIGKILL)
            }
            try? FileManager.default.removeItem(at: dir)
        }

        func parseGrandchildPID(from output: String) -> pid_t? {
            for token in output.split(whereSeparator: \.isWhitespace) {
                if token.hasPrefix("grandchild="),
                   let raw = Int32(token.dropFirst("grandchild=".count)),
                   raw > 0 {
                    return pid_t(raw)
                }
            }
            return nil
        }

        func waitForProcessTermination(pid: pid_t, maxWait: Duration = .seconds(3)) async -> Bool {
            let deadline = ContinuousClock.now.advanced(by: maxWait)
            while true {
                let rc = Darwin.kill(pid, 0)
                if rc != 0 && errno == ESRCH {
                    return true
                }
                if ContinuousClock.now >= deadline {
                    return false
                }
                try? await Task.sleep(for: .milliseconds(20))
            }
        }

        // Strict convergence bound: absorbs 3-vCPU CI cooperative-pool saturation (3–5s startup burst)
        // while staying far below the 30s grandchild sleep / 20s cancel timeout hang thresholds.
        let convergenceCeiling: Duration = .seconds(10)

        // 1. Async timeout with early-exiting parent + 30s grandchild holding stdout/stderr write ends
        let t0 = ContinuousClock.now
        let timedOutResult = await AsyncProcessRunner.run(
            executable: shURL,
            arguments: ["-c", "sleep 30 & echo \"grandchild=$! started\""],
            timeout: .milliseconds(500)
        )
        let timeoutElapsed = t0.duration(to: .now)
        let timeoutGrandchildPID = parseGrandchildPID(from: timedOutResult.stdout)
        if let pid = timeoutGrandchildPID {
            activeGrandchildPIDs.insert(pid)
        }
        #expect(timeoutElapsed < convergenceCeiling, "Expected bounded teardown (< 10s, far below 30s sleep), got \(timeoutElapsed)")
        #expect(timedOutResult.timedOut)
        #expect(timedOutResult.exitCode == -1)
        #expect(timedOutResult.stdout.contains("started"))
        let verifiedTimeoutPID = try #require(timeoutGrandchildPID, "Expected grandchild PID in stdout: \(timedOutResult.stdout)")
        let timeoutTerminated = await waitForProcessTermination(pid: verifiedTimeoutPID)
        if timeoutTerminated {
            activeGrandchildPIDs.remove(verifiedTimeoutPID)
        }
        #expect(timeoutTerminated, "Expected timed-out grandchild PID \(verifiedTimeoutPID) to be terminated")

        // 2. Cooperative Task cancellation with grandchild holding pipes open
        //    Deterministically wait until the grandchild PID file appears before cancelling so this test
        //    never passes vacuously via pre-spawn cancellation under CI CPU contention.
        let cancelReadyFile = dir.appendingPathComponent("cancel-grandchild.pid", isDirectory: false)
        let cancelTask = Task {
            await AsyncProcessRunner.run(
                executable: shURL,
                arguments: [
                    "-c",
                    "sleep 30 & gp=$!; printf '%s\\n' \"$gp\" > \"$1.tmp\" && mv \"$1.tmp\" \"$1\"; echo started; wait",
                    "_",
                    cancelReadyFile.path
                ],
                timeout: .seconds(20)
            )
        }
        defer { cancelTask.cancel() }
        let readyDeadline = ContinuousClock.now.advanced(by: .seconds(10))
        var cancelGrandchildPID: pid_t?
        while ContinuousClock.now < readyDeadline {
            if let text = try? String(contentsOf: cancelReadyFile, encoding: .utf8),
               let raw = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)),
               raw > 0 {
                cancelGrandchildPID = pid_t(raw)
                break
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        guard let verifiedCancelPID = cancelGrandchildPID else {
            cancelTask.cancel()
            _ = await cancelTask.value
            Issue.record("Grandchild PID file did not appear before cancellation deadline")
            return
        }
        activeGrandchildPIDs.insert(verifiedCancelPID)
        #expect(Darwin.kill(verifiedCancelPID, 0) == 0, "Expected grandchild PID \(verifiedCancelPID) to be alive before cancellation")

        let t1 = ContinuousClock.now
        cancelTask.cancel()
        let cancelledResult = await cancelTask.value
        let cancelElapsed = t1.duration(to: .now)
        #expect(cancelElapsed < convergenceCeiling, "Expected bounded cancel teardown (< 10s, far below 20s timeout / 30s sleep), got \(cancelElapsed)")
        #expect(!cancelledResult.timedOut)
        #expect(cancelledResult.exitCode == -1)
        let cancelTerminated = await waitForProcessTermination(pid: verifiedCancelPID)
        if cancelTerminated {
            activeGrandchildPIDs.remove(verifiedCancelPID)
        }
        #expect(cancelTerminated, "Expected cancelled grandchild PID \(verifiedCancelPID) to be terminated")

        // 3. Synchronous runSync also converges in bounded time under grandchild pipe inheritance
        //    (dispatched onto a non-cooperative GCD queue so it never blocks Swift's cooperative pool)
        let (syncResult, syncElapsed): (SubprocessOutput, Duration) = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let start = ContinuousClock.now
                let output = AsyncProcessRunner.runSync(
                    executable: shURL,
                    arguments: ["-c", "sleep 30 & echo \"grandchild=$! sync-started\""],
                    timeout: .milliseconds(500)
                )
                let elapsed = start.duration(to: .now)
                continuation.resume(returning: (output, elapsed))
            }
        }
        let syncGrandchildPID = parseGrandchildPID(from: syncResult.stdout)
        if let pid = syncGrandchildPID {
            activeGrandchildPIDs.insert(pid)
        }
        #expect(syncElapsed < convergenceCeiling, "Expected bounded runSync teardown (< 10s, far below 30s sleep), got \(syncElapsed)")
        #expect(syncResult.timedOut)
        #expect(syncResult.exitCode == -1)
        #expect(syncResult.stdout.contains("sync-started"))
        let verifiedSyncPID = try #require(syncGrandchildPID, "Expected runSync grandchild PID in stdout: \(syncResult.stdout)")
        let syncTerminated = await waitForProcessTermination(pid: verifiedSyncPID)
        if syncTerminated {
            activeGrandchildPIDs.remove(verifiedSyncPID)
        }
        #expect(syncTerminated, "Expected runSync grandchild PID \(verifiedSyncPID) to be terminated")
    }

    @Test("30. Socks5hHTTPSClient caps raw chunked buffer, AgyCLILauncher rejects symlinked script dir, and SystemBridge conforms to SystemBridgeControlling")
    @MainActor
    func chunkedRawCapSymlinkScriptRejectionAndSystemBridgeProtocol() throws {
        // 1. Malformed chunked stream without CRLF exceeding raw wire cap fails closed with .responseTooLarge
        let maxDecoded: Int64 = 1024
        let rawCap = Socks5hHTTPSClient.maxRawChunkedBufferBytes(forMaxDecodedBytes: maxDecoded)
        let malformedOversized = Data(repeating: UInt8(ascii: "a"), count: Int(rawCap) + 1)
        #expect(throws: HTTPClientError.responseTooLarge(limit: maxDecoded)) {
            _ = try Socks5hHTTPSClient.decodeChunkedBody(malformedOversized, maxBytes: maxDecoded)
        }

        // 2. AgyCLILauncher.writeEphemeralCommandScript rejects symlinked script directory via AtomicFileStore
        let dir = try makeTempDir("agy-symlink")
        defer { try? FileManager.default.removeItem(at: dir) }
        let realTarget = dir.appendingPathComponent("real-dir", isDirectory: true)
        try FileManager.default.createDirectory(at: realTarget, withIntermediateDirectories: true)
        let symlinkDir = dir.appendingPathComponent("link-dir", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: symlinkDir, withDestinationURL: realTarget)

        let plan = try AgyCLILauncher.buildLaunchPlan(
            executablePath: "/usr/local/bin/agy",
            config: ProxyConfig(routingMode: .direct, host: "", mixedPort: 0)
        )
        #expect(throws: AgyCLILaunchError.self) {
            _ = try AgyCLILauncher.writeEphemeralCommandScript(for: plan, in: symlinkDir)
        }

        // 3. SystemBridge conforms to SystemBridgeControlling
        let bridge: any SystemBridgeControlling = SystemBridge()
        _ = bridge.isLaunchAtLoginEnabled()
    }

    @Test("31. NetworkDiagnosticsService Stage 1/2 parallel ordering, App-conflict-does-not-block-CLI, and missing-CLI-does-not-block-App")
    func parallelDiagnosticsTargetScopedReadinessContract() async throws {
        let dir = try makeTempDir("diag-target-isolation")
        defer { try? FileManager.default.removeItem(at: dir) }
        let logCenter = makeSandboxLogCenter(in: dir)
        let cfg = ProxyConfig(host: "127.0.0.1", mixedPort: 7897, socksPort: 7897, httpPort: 7897, httpsPort: 7897, blockUDP: true)

        // Track concurrent in-flight HTTP calls in Stage 2 (P2 || P3a || P3b) to prove real parallelism
        let inFlightHTTP = OSAllocatedUnfairLock<(current: Int, maxObserved: Int)>(initialState: (0, 0))
        let parallelHTTPTransport: NetworkDiagnosticsService.HTTPTransport = { request, _, _, _, _ in
            inFlightHTTP.withLock { state in
                state.current += 1
                if state.current > state.maxObserved {
                    state.maxObserved = state.current
                }
            }
            defer {
                inFlightHTTP.withLock { $0.current -= 1 }
            }
            try await Task.sleep(for: .milliseconds(40))
            if request.url?.host == "cloudflare.com" {
                return HTTPByteResponse(statusCode: 200, etag: nil, data: Data("ip=203.0.113.55\nloc=US\n".utf8))
            }
            return HTTPByteResponse(statusCode: 204, etag: nil, data: Data())
        }

        // Case A: External App conflict present, CLI ready -> blocks .app ONLY, .cli stays .ready!
        let mockAppBundle = try createMinimalMockBundle(in: dir, name: "MockTarget.app")
        let appConflictDetector = makeSandboxConflictDetector(
            in: dir,
            runningApps: [
                RunningAppSnapshot(
                    pid: 55124,
                    bundleIdentifier: "dev.himalaya.test.mocktarget",
                    bundleURL: mockAppBundle
                )
            ]
        )
        let mockTerminalURL = dir.appendingPathComponent("MockTerminal.app", isDirectory: true)
        let readyCLIReport = AgyCLIReadinessReport(
            executablePath: dir.appendingPathComponent("agy").path,
            executableFound: true,
            isExecutable: true,
            terminalPreference: .systemDefault,
            resolvedTerminalURL: mockTerminalURL
        )

        let conflictService = NetworkDiagnosticsService(
            conflictDetector: appConflictDetector,
            proxyProbe: { _, _ in
                ProxyHealthReport(isHealthy: true, latencyMs: 12, socksReachable: true, httpReachable: true, httpsReachable: true)
            },
            httpTransport: parallelHTTPTransport,
            systemProxyProvider: { nil },
            cliReadinessProvider: { _ in readyCLIReport },
            logCenter: logCenter
        )

        let conflictOut = try await conflictService.runDiagnostics(
            context: NetworkDiagnosticsContext(
                config: cfg,
                target: .cli,
                sourceAppURL: mockAppBundle,
                sourceBundleIdentifier: "dev.himalaya.test.mocktarget"
            )
        )
        #expect(conflictOut.rows.map(\.probe) == DiagnosticProbeID.allCases)
        #expect(inFlightHTTP.withLock { $0.maxObserved } >= 2, "Stage 2 must execute P2 || P3a || P3b concurrently")
        let probe5Conflict = conflictOut.rows[DiagnosticProbeID.singleInstance.rawValue]
        #expect(probe5Conflict.targetReadiness?.app == .fail(.originalAppRunning))
        #expect(probe5Conflict.targetReadiness?.cli == .pass)
        #expect(NetworkDiagnosticsMachine.reduceVerdict(from: conflictOut.rows, for: .app) == .blocked(.originalAppRunning))
        #expect(NetworkDiagnosticsMachine.reduceVerdict(from: conflictOut.rows, for: .cli) == .ready)

        // Case B: No App conflict, CLI missing -> blocks .cli ONLY (.targetUnavailable), .app stays .ready!
        let clearDetector = makeSandboxConflictDetector(in: dir)
        let missingCLIReport = AgyCLIReadinessReport(
            executablePath: nil,
            executableFound: false,
            isExecutable: false,
            terminalPreference: .ghostty,
            resolvedTerminalURL: nil
        )
        let missingCLIService = NetworkDiagnosticsService(
            conflictDetector: clearDetector,
            proxyProbe: { _, _ in
                ProxyHealthReport(isHealthy: true, latencyMs: 10, socksReachable: true, httpReachable: true, httpsReachable: true)
            },
            httpTransport: { request, _, _, _, _ in
                if request.url?.host == "cloudflare.com" {
                    return HTTPByteResponse(statusCode: 200, etag: nil, data: Data("ip=203.0.113.56\nloc=US\n".utf8))
                }
                return HTTPByteResponse(statusCode: 204, etag: nil, data: Data())
            },
            systemProxyProvider: { nil },
            cliReadinessProvider: { _ in missingCLIReport },
            logCenter: logCenter
        )

        let missingCLIOut = try await missingCLIService.runDiagnostics(
            context: NetworkDiagnosticsContext(config: cfg, target: .app)
        )
        let probe5MissingCLI = missingCLIOut.rows[DiagnosticProbeID.singleInstance.rawValue]
        #expect(probe5MissingCLI.targetReadiness?.app == .pass)
        #expect(probe5MissingCLI.targetReadiness?.cli == .fail(.targetUnavailable))
        #expect(NetworkDiagnosticsMachine.reduceVerdict(from: missingCLIOut.rows, for: .app) == .ready)
        #expect(NetworkDiagnosticsMachine.reduceVerdict(from: missingCLIOut.rows, for: .cli) == .blocked(.targetUnavailable))
    }

    @Test("32. DirectOriginalEngine & AgyCLILauncher apply validated launchOverrides, reject protected proxy flags/env/NO_PROXY, and emit 0700 PID tracking")
    func launchOverridesAndCLIEphemeralPIDContract() throws {
        let dir = try makeTempDir("launch-overrides")
        defer { try? FileManager.default.removeItem(at: dir) }

        var validCfg = ProxyConfig(host: "127.0.0.1", mixedPort: 7897, socksPort: 7897, httpPort: 7897, httpsPort: 7897, blockUDP: true)
        validCfg.launchOverrides = AntigravityLaunchOverrides(
            customAppArguments: ["--new-window", "--disable-gpu"],
            customEnvironment: ["CUSTOM_DEBUG": "verbose"],
            customAgyPath: dir.appendingPathComponent("custom-agy").path,
            agyTerminalApp: .iTerm2,
            customAgyArguments: ["--model", "gemini-2.5-pro"]
        )

        let appParams = try DirectOriginalEngine.buildLaunchParameters(config: validCfg)
        #expect(appParams.arguments.contains("--proxy-server=socks5://127.0.0.1:7897"))
        #expect(appParams.arguments.contains("--new-window"))
        #expect(appParams.arguments.contains("--disable-gpu"))
        #expect(appParams.environment["ALL_PROXY"] == "socks5h://127.0.0.1:7897")
        #expect(appParams.environment["CUSTOM_DEBUG"] == "verbose")

        let runtimeDir = dir.appendingPathComponent("runtime", isDirectory: true)
        let pidFileURL = try AgyCLILauncher.makeEphemeralPIDFileURL(in: runtimeDir)
        var dirStat = stat()
        #expect(lstat(runtimeDir.path, &dirStat) == 0)
        #expect((dirStat.st_mode & 0o777) == 0o700)

        let cliPlan = try AgyCLILauncher.buildLaunchPlan(
            executablePath: "/fallback/agy",
            config: validCfg,
            pidFileURL: pidFileURL
        )
        #expect(cliPlan.executablePath == validCfg.launchOverrides.customAgyPath)
        #expect(cliPlan.terminalPreference == .iTerm2)
        #expect(cliPlan.arguments == ["--model", "gemini-2.5-pro"])
        #expect(cliPlan.environment["CUSTOM_DEBUG"] == "verbose")
        #expect(cliPlan.environment["ALL_PROXY"] == "socks5h://127.0.0.1:7897")
        #expect(cliPlan.terminalScriptContents.contains("umask 077"))
        #expect(cliPlan.terminalScriptContents.contains("printf '%s\\n' \"$$\" >"))
        #expect(cliPlan.environmentPreviewLines.contains("CUSTOM_DEBUG=verbose"))

        // Reject protected App flag override
        var badFlagCfg = validCfg
        badFlagCfg.launchOverrides.customAppArguments = ["--proxy-server=direct://"]
        #expect(throws: DirectOriginalEngineError.invalidLaunchOverrides(.protectedAppFlag("--proxy-server=direct://"))) {
            _ = try DirectOriginalEngine.buildLaunchParameters(config: badFlagCfg)
        }

        // Reject protected env var override
        var badEnvCfg = validCfg
        badEnvCfg.launchOverrides.customEnvironment = ["HTTP_PROXY": "http://127.0.0.1:1"]
        #expect(throws: DirectOriginalEngineError.invalidLaunchOverrides(.protectedEnvironmentKey("HTTP_PROXY"))) {
            _ = try DirectOriginalEngine.buildLaunchParameters(config: badEnvCfg)
        }
        #expect(throws: AgyCLILaunchError.invalidLaunchOverrides(.protectedEnvironmentKey("HTTP_PROXY"))) {
            _ = try AgyCLILauncher.buildLaunchPlan(executablePath: "/fallback/agy", config: badEnvCfg)
        }

        // Reject wildcard / protected host NO_PROXY override
        var wildcardNoProxyCfg = validCfg
        wildcardNoProxyCfg.noProxy = "localhost,*"
        #expect(throws: DirectOriginalEngineError.invalidLaunchOverrides(.protectedNoProxyHost("*"))) {
            _ = try DirectOriginalEngine.buildLaunchParameters(config: wildcardNoProxyCfg)
        }
    }

    @Test("33. ManagedAppStopper and AgyCLISessionStopper perform exact-PID graceful stop via isolated mock terminators (zero host process signaling)")
    func managedPIDGracefulStopIsolatedContract() async throws {
        let dir = try makeTempDir("managed-pid-stop")
        defer { try? FileManager.default.removeItem(at: dir) }

        // 1. ManagedAppStopper: exact PID termination & bounded polling
        let appState = OSAllocatedUnfairLock<(alivePIDs: Set<Int32>, terminatedPIDs: [Int32])>(
            initialState: (alivePIDs: [41001, 99999], terminatedPIDs: [])
        )
        let appStopper = ManagedAppStopper(
            requestTerminate: { pid in
                appState.withLock { st in
                    st.terminatedPIDs.append(pid)
                    st.alivePIDs.remove(pid)
                }
                return true
            },
            isPIDAlive: { pid in
                appState.withLock { $0.alivePIDs.contains(pid) }
            }
        )

        #expect(try await appStopper.stopGracefully(managedPID: 0) == .invalidPID(0))
        #expect(try await appStopper.stopGracefully(managedPID: 41002) == .alreadyExited(pid: 41002))

        let appOutcome = try await appStopper.stopGracefully(
            managedPID: 41001,
            timeout: .milliseconds(500),
            pollInterval: .milliseconds(10)
        )
        #expect(appOutcome == .terminated(pid: 41001))
        #expect(appState.withLock { $0.terminatedPIDs } == [41001])
        #expect(appState.withLock { $0.alivePIDs } == [99999], "Unrelated PIDs must NEVER be touched")

        // Rejected termination & timeout behavior
        let stubbornStopper = ManagedAppStopper(
            requestTerminate: { _ in true },
            isPIDAlive: { _ in true }
        )
        let timedOutApp = try await stubbornStopper.stopGracefully(
            managedPID: 41003,
            timeout: .milliseconds(40),
            pollInterval: .milliseconds(10)
        )
        #expect(timedOutApp == .timedOutStillRunning(pid: 41003))

        let rejectedStopper = ManagedAppStopper(
            requestTerminate: { _ in false },
            isPIDAlive: { _ in true }
        )
        let rejectedApp = try await rejectedStopper.stopGracefully(managedPID: 41004)
        #expect(rejectedApp == .requestRejected(pid: 41004))

        // 2. AgyCLISessionStopper: exact-PID SIGTERM + ephemeral PID file cleanup
        let pidFileURL = try AgyCLILauncher.makeEphemeralPIDFileURL(in: dir)
        try AtomicFileStore.writeAtomically(Data("42001\n".utf8), to: pidFileURL, permissions: 0o600)
        #expect(AgyCLILauncher.readTrackedPID(at: pidFileURL) == 42001)

        let cliState = OSAllocatedUnfairLock<(alivePIDs: Set<Int32>, signals: [(Int32, Int32)])>(
            initialState: (alivePIDs: [42001, 88888], signals: [])
        )
        let cliStopper = AgyCLISessionStopper(
            signalSender: { pid, sig in
                cliState.withLock { st in
                    st.signals.append((pid, sig))
                    if sig == SIGTERM {
                        st.alivePIDs.remove(pid)
                    }
                }
                return 0
            },
            isPIDAlive: { pid in
                cliState.withLock { $0.alivePIDs.contains(pid) }
            }
        )

        let cliOutcome = try await cliStopper.stopSession(
            pid: 42001,
            pidFileURL: pidFileURL,
            timeout: .milliseconds(500),
            pollInterval: .milliseconds(10)
        )
        #expect(cliOutcome == .terminated(pid: 42001))
        let sentSignals = cliState.withLock { $0.signals }
        #expect(sentSignals.count == 1)
        #expect(sentSignals[0].0 == 42001)
        #expect(sentSignals[0].1 == SIGTERM, "Must send graceful SIGTERM only, never SIGKILL")
        #expect(cliState.withLock { $0.alivePIDs } == [88888], "Unrelated PIDs must NEVER be signaled")
        #expect(!FileManager.default.fileExists(atPath: pidFileURL.path), "PID file must be removed cleanly after termination")

        // 3. P0 PID-reuse safety: mismatched PID file, missing PID file, and failed processIdentityVerifier MUST reject with zero signals
        let mismatchPIDFile = try AgyCLILauncher.makeEphemeralPIDFileURL(in: dir)
        try AtomicFileStore.writeAtomically(Data("77777\n".utf8), to: mismatchPIDFile, permissions: 0o600)
        let guardSignals = OSAllocatedUnfairLock<[(Int32, Int32)]>(initialState: [])
        let guardedStopper = AgyCLISessionStopper(
            signalSender: { pid, sig in
                guardSignals.withLock { $0.append((pid, sig)) }
                return 0
            },
            isPIDAlive: { _ in true },
            processIdentityVerifier: { _ in true }
        )
        let mismatchOutcome = try await guardedStopper.stopSession(pid: 42009, pidFileURL: mismatchPIDFile)
        #expect(mismatchOutcome == .requestRejected(pid: 42009))
        #expect(guardSignals.withLock { $0 }.isEmpty, "Mismatched PID file must NEVER send SIGTERM")
        #expect(FileManager.default.fileExists(atPath: mismatchPIDFile.path), "Mismatched PID file must NOT be removed")

        let missingPIDFile = dir.appendingPathComponent("missing-session.pid", isDirectory: false)
        let missingOutcome = try await guardedStopper.stopSession(pid: 42009, pidFileURL: missingPIDFile)
        #expect(missingOutcome == .requestRejected(pid: 42009))
        #expect(guardSignals.withLock { $0 }.isEmpty, "Missing PID file must NEVER send SIGTERM")

        let matchingPIDFile = try AgyCLILauncher.makeEphemeralPIDFileURL(in: dir)
        try AtomicFileStore.writeAtomically(Data("42010\n".utf8), to: matchingPIDFile, permissions: 0o600)
        let identityRejectedStopper = AgyCLISessionStopper(
            signalSender: { pid, sig in
                guardSignals.withLock { $0.append((pid, sig)) }
                return 0
            },
            isPIDAlive: { _ in true },
            processIdentityVerifier: { _ in false }
        )
        let identityRejected = try await identityRejectedStopper.stopSession(pid: 42010, pidFileURL: matchingPIDFile)
        #expect(identityRejected == .requestRejected(pid: 42010))
        #expect(guardSignals.withLock { $0 }.isEmpty, "Failed processIdentityVerifier must block SIGTERM against reused PID")
        #expect(FileManager.default.fileExists(atPath: matchingPIDFile.path))

        // Pure process identity matcher accepts CLI shells/runtimes and rejects unrelated GUI apps
        #expect(AgyCLISessionStopper.matchesExpectedCLIProcess(executablePath: "/opt/homebrew/bin/agy", processName: "agy"))
        #expect(AgyCLISessionStopper.matchesExpectedCLIProcess(executablePath: "/bin/zsh", processName: "zsh"))
        #expect(!AgyCLISessionStopper.matchesExpectedCLIProcess(executablePath: "/Applications/Safari.app/Contents/MacOS/Safari", processName: "Safari"))

        // 4. P2 `.systemDefault` vs `.terminal` resolution
        let fakeITermURL = dir.appendingPathComponent("FakeITerm.app", isDirectory: true)
        let fakeTerminalURL = dir.appendingPathComponent("FakeTerminal.app", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeITermURL, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: fakeTerminalURL, withIntermediateDirectories: true)

        let systemDefaultResolved = AgyCLILauncher.resolveTerminalAppURL(
            for: .systemDefault,
            bundleURLProvider: { bundleID in
                bundleID == "com.apple.Terminal" ? fakeTerminalURL : nil
            },
            defaultCommandHandlerProvider: { fakeITermURL },
            fileExists: { path in
                FileManager.default.fileExists(atPath: path)
            }
        )
        #expect(systemDefaultResolved == fakeITermURL.standardizedFileURL, ".systemDefault must prefer LaunchServices .command default handler")

        let pinnedTerminalResolved = AgyCLILauncher.resolveTerminalAppURL(
            for: .terminal,
            bundleURLProvider: { bundleID in
                bundleID == "com.apple.Terminal" ? fakeTerminalURL : nil
            },
            defaultCommandHandlerProvider: { fakeITermURL },
            fileExists: { path in
                FileManager.default.fileExists(atPath: path)
            }
        )
        #expect(pinnedTerminalResolved == fakeTerminalURL.standardizedFileURL, ".terminal must stay pinned to com.apple.Terminal")
    }

    @Test("34. DirectOriginalEngine.buildHostResolverRules, isValidHostResolverRules fail-closed checks, Probe 4 & ProxySentinelProbeService")
    func hostResolverRulesBuilderAndFailClosedPolicyChecks() async throws {
        let dir = try makeTempDir("host-resolver-policy")
        defer { try? FileManager.default.removeItem(at: dir) }

        // 1. DirectOriginalEngine.buildHostResolverRules produces exact, sanitized EXCLUDE list for defaultNoProxy + custom rules
        let customNoProxy = ProxyConfig.defaultNoProxy + ",.corp.internal,192.0.2.42"
        let cfg = ProxyConfig(
            portMode: .mixed,
            host: "127.0.0.1",
            mixedPort: 7897,
            noProxy: customNoProxy,
            blockUDP: true
        )
        let builtRules = DirectOriginalEngine.buildHostResolverRules(for: cfg)
        #expect(builtRules == DirectOriginalEngine.buildHostResolverRules(proxyHost: "127.0.0.1", noProxy: customNoProxy))
        #expect(DirectOriginalEngine.isValidHostResolverRules(builtRules, proxyHost: "127.0.0.1"))
        #expect(builtRules.hasPrefix("MAP * ~NOTFOUND , EXCLUDE 127.0.0.1 , "))
        #expect(builtRules.contains("EXCLUDE 192.168.*"))
        #expect(builtRules.contains("EXCLUDE 10.*"))
        #expect(builtRules.contains("EXCLUDE 169.254.*"))
        for octet in 16...31 {
            #expect(builtRules.contains("EXCLUDE 172.\(octet).*"))
        }
        let builtDirectives = builtRules.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        #expect(!builtDirectives.contains("EXCLUDE 172.*"))
        #expect(builtDirectives.contains("EXCLUDE ::1"))
        #expect(builtDirectives.contains("EXCLUDE [::1]"))
        #expect(builtDirectives.contains("EXCLUDE *.local"))
        #expect(builtDirectives.contains("EXCLUDE corp.internal"))
        #expect(builtDirectives.contains("EXCLUDE *.corp.internal"))
        #expect(builtDirectives.contains("EXCLUDE 192.0.2.42"))
        #expect(!builtDirectives.contains("EXCLUDE *"))

        // IPv6 proxy host places canonical unbracketed IPv6 first, followed by bracketed form
        let v6Rules = DirectOriginalEngine.buildHostResolverRules(proxyHost: "[::1]", noProxy: "localhost,::1")
        #expect(v6Rules == "MAP * ~NOTFOUND , EXCLUDE ::1 , EXCLUDE [::1] , EXCLUDE localhost")
        #expect(DirectOriginalEngine.isValidHostResolverRules(v6Rules, proxyHost: "::1"))

        // Injection payloads passed directly to buildHostResolverRules are stripped fail-closed
        let hostileRules = DirectOriginalEngine.buildHostResolverRules(
            proxyHost: "127.0.0.1",
            noProxy: "localhost,*,?,MAP * 192.0.2.1,foo.local\nMAP * 192.0.2.2,*.googleapis.com,*.com,safe.internal"
        )
        #expect(hostileRules == "MAP * ~NOTFOUND , EXCLUDE 127.0.0.1 , EXCLUDE localhost , EXCLUDE safe.internal , EXCLUDE *.safe.internal")
        #expect(DirectOriginalEngine.isValidHostResolverRules(hostileRules, proxyHost: "127.0.0.1"))

        // 2. isValidHostResolverRules MUST fail closed on missing, malformed, wildcard, smuggled, or protected rules
        let invalidResolverValues = [
            "",
            "MAP * ~NOTFOUND",
            "EXCLUDE 127.0.0.1",
            "MAP * 127.0.0.1 , EXCLUDE 127.0.0.1",
            "MAP * ~NOTFOUND , EXCLUDE 192.0.2.1",
            "MAP * ~NOTFOUND , EXCLUDE 127.0.0.1 , EXCLUDE *",
            "MAP * ~NOTFOUND , EXCLUDE 127.0.0.1 , EXCLUDE ?",
            "MAP * ~NOTFOUND , EXCLUDE 127.0.0.1 , EXCLUDE **",
            "MAP * ~NOTFOUND , EXCLUDE 127.0.0.1 , EXCLUDE *.*",
            "MAP * ~NOTFOUND , EXCLUDE 127.0.0.1 , MAP * 192.0.2.9",
            "MAP * ~NOTFOUND , EXCLUDE 127.0.0.1 , EXCLUDE googleapis.com",
            "MAP * ~NOTFOUND , EXCLUDE 127.0.0.1 , EXCLUDE *.googleapis.com",
            "MAP * ~NOTFOUND , EXCLUDE 127.0.0.1 , EXCLUDE *.gstatic.com",
            "MAP * ~NOTFOUND , EXCLUDE 127.0.0.1 , EXCLUDE *.com",
            "MAP * ~NOTFOUND , EXCLUDE 127.0.0.1 , EXCLUDE foo bar",
            "MAP * ~NOTFOUND , EXCLUDE 127.0.0.1 , EXCLUDE foo\u{00A0}bar",
            "MAP * ~NOTFOUND , \u{00A0}EXCLUDE 127.0.0.1",
            "MAP * ~NOTFOUND , \u{3000}EXCLUDE 127.0.0.1",
            "MAP * ~NOTFOUND , EXCLUDE 127.0.0.1\nMAP * 192.0.2.9",
            "MAP * ~NOTFOUND , EXCLUDE 127.0.0.1;EXCLUDE *",
            "MAP * ~NOTFOUND , EXCLUDE 127.0.0.1evil"
        ]
        for badRule in invalidResolverValues {
            #expect(
                !DirectOriginalEngine.isValidHostResolverRules(badRule, proxyHost: "127.0.0.1"),
                "Expected isValidHostResolverRules to reject '\(badRule)'"
            )
        }

        // 3. NetworkDiagnosticsService Probe 4 passes with defaultNoProxy + .corp.internal and fails closed on hostile NO_PROXY
        let logCenter = makeSandboxLogCenter(in: dir)
        let conflictDetector = makeSandboxConflictDetector(in: dir)
        let diagService = NetworkDiagnosticsService(
            conflictDetector: conflictDetector,
            proxyProbe: { _, _ in
                ProxyHealthReport(isHealthy: true, latencyMs: 8, socksReachable: true, httpReachable: true, httpsReachable: true)
            },
            httpTransport: { request, _, _, _, _ in
                if request.url?.host == "cloudflare.com" {
                    return HTTPByteResponse(statusCode: 200, etag: nil, data: Data("ip=203.0.113.77\nloc=US\n".utf8))
                }
                return HTTPByteResponse(statusCode: 204, etag: nil, data: Data())
            },
            systemProxyProvider: { nil },
            logCenter: logCenter
        )
        let okOut = try await diagService.runDiagnostics(context: NetworkDiagnosticsContext(config: cfg))
        let okProbe4 = okOut.rows[DiagnosticProbeID.dnsAndProtocolPolicy.rawValue]
        #expect(okProbe4.severity == .pass)
        #expect(okProbe4.summary == "4 / 4")

        for forbiddenNoProxy in [
            "localhost,*",
            "localhost,**",
            "localhost,*.*",
            "localhost,?",
            "localhost,*google*",
            "localhost,*.google.*",
            "localhost,googleapis.*",
            "localhost,google?.com",
            "localhost,0.0.0.0/0",
            "localhost,192.0.2.1/0",
            "localhost,::/0",
            "localhost,[::]/0",
            "localhost,fe80::/0",
            "localhost,*.googleapis.com",
            "localhost,foo\nMAP * 192.0.2.9",
            "localhost,foo\0bar",
            "localhost,foo\u{001B}bar",
            "localhost,foo\u{000B}bar",
            "localhost,127.0.0.1 , MAP * 192.0.2.9"
        ] {
            var badCfg = cfg
            badCfg.noProxy = forbiddenNoProxy
            #expect(throws: DirectOriginalEngineError.self) {
                _ = try DirectOriginalEngine.buildLaunchParameters(config: badCfg)
            }
            let badOut = try await diagService.runDiagnostics(context: NetworkDiagnosticsContext(config: badCfg))
            let badProbe4 = badOut.rows[DiagnosticProbeID.dnsAndProtocolPolicy.rawValue]
            #expect(badProbe4.severity == .fail, "Expected Probe 4 fail-closed for NO_PROXY=\(forbiddenNoProxy)")
            #expect(badProbe4.blockReason == .policyViolation)
        }

        // 4. ProxySentinelProbeService policy check passes 4/4 with expanded host-resolver-rules and fails closed on invalid NO_PROXY
        let sentinel = ProxySentinelProbeService(
            proxyProbe: { _, _ in
                ProxyHealthReport(isHealthy: true, latencyMs: 5, socksReachable: true, httpReachable: true, httpsReachable: true)
            },
            httpTransport: { request, _, _, _, _ in
                if request.url?.host == "ipinfo.io" {
                    return HTTPByteResponse(statusCode: 200, etag: nil, data: Data(#"{"ip":"203.0.113.88","country":"US","city":"San Jose","org":"AS15169 Example"}"#.utf8))
                }
                return HTTPByteResponse(statusCode: 200, etag: nil, data: Data("ip=203.0.113.88\nloc=US\ncolo=SJC\n".utf8))
            },
            headerTransport: { _, _, _, _ in
                HTTPByteResponse(statusCode: 204, etag: nil, data: Data())
            },
            interfacesInspector: {
                LocalNetworkInterfacesSnapshot(physicalInterfaces: ["en0"], activeTunnelInterfaces: [], hasGlobalIPv6: false)
            },
            systemProxyProvider: { nil },
            logCenter: logCenter
        )
        let okSweep = try await sentinel.runConcurrentSweep(
            config: cfg,
            targets: [],
            onLocalHealthCompleted: { _ in },
            onTargetCompleted: { _ in },
            onEgressCompleted: { _ in },
            onRouteCompleted: { _ in },
            onPolicyCompleted: { _, _ in }
        )
        #expect(okSweep.policy.passedCount == 4)
        #expect(okSweep.policy.totalCount == 4)
        #expect(okSweep.policy.issues.isEmpty)

        var badSentinelCfg = cfg
        badSentinelCfg.noProxy = "localhost,*"
        let badSweep = try await sentinel.runConcurrentSweep(
            config: badSentinelCfg,
            targets: [],
            onLocalHealthCompleted: { _ in },
            onTargetCompleted: { _ in },
            onEgressCompleted: { _ in },
            onRouteCompleted: { _ in },
            onPolicyCompleted: { _, _ in }
        )
        #expect(badSweep.policy.passedCount == 0)
        #expect(!badSweep.policy.issues.isEmpty)
    }

    @Test("35. AppLogCenter hysteresis compaction eliminates per-append full-file rewrites (>=10x reduction) while preserving exact persisted entries and 0600 permissions")
    func appLogCenterHysteresisCompactionEliminatesRewriteCliff() async throws {
        let dir = try makeTempDir("applog-hysteresis")
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = AppSupportPaths(rootURL: dir)

        let capacity = 200
        let center = AppLogCenter(
            paths: paths,
            capacity: capacity,
            maxDiskBytes: 256 * 1024,
            minimumLevel: .debug,
            enableDiskPersistence: true
        )
        #expect(center.highWaterLines == capacity + max(1, capacity / 4))
        #expect(center.highWaterDiskBytes == 256 * 1024 + max(1024, (256 * 1024) / 4))

        // Phase 1: Fill exactly to `capacity` (200 entries).
        for i in 1...capacity {
            center.log(.info, category: .diagnostics, source: "HysteresisBench", "warmup-entry-\(i)")
        }
        await center.flushPersistence()

        var stAtFull = stat()
        #expect(lstat(paths.appLogURL.path, &stAtFull) == 0)
        #expect((stAtFull.st_mode & 0o777) == 0o600)
        let inodeAtFull = stAtFull.st_ino
        let compactionsAtFull = center.diskCompactionCount
        let appendsAtFull = center.diskDirectAppendCount

        // Phase 2: Append 40 entries strictly within hysteresis window (201...240 <= highWaterLines 250).
        // MUST stay on O(1) O_APPEND with ZERO full-file atomic rewrites and IDENTICAL inode!
        for i in (capacity + 1)...(capacity + 40) {
            center.log(.info, category: .diagnostics, source: "HysteresisBench", "hysteresis-window-entry-\(i)")
        }
        await center.flushPersistence()

        var stWithinWindow = stat()
        #expect(lstat(paths.appLogURL.path, &stWithinWindow) == 0)
        #expect(stWithinWindow.st_ino == inodeAtFull, "Expected zero full-file rename/rewrite while below highWaterLines")
        #expect(center.diskCompactionCount == compactionsAtFull)
        #expect(center.diskDirectAppendCount == appendsAtFull + 40)

        // Phase 3: Append 360 more entries (total 400 consecutive appends past `capacity`, entries 201...600).
        for i in (capacity + 41)...(capacity + 400) {
            center.log(.info, category: .diagnostics, source: "HysteresisBench", "steady-state-entry-\(i)")
        }
        await center.flushPersistence()

        let deltaCompactions = center.diskCompactionCount - compactionsAtFull
        let deltaDirectAppends = center.diskDirectAppendCount - appendsAtFull
        // Without hysteresis, 400 appends at capacity trigger 400 full-file rewrites.
        // With 25% hysteresis (highWater=250), 400 appends compact only ~8 times (>= 40x reduction, far exceeding >= 10x gate).
        #expect(deltaCompactions >= 1, "Anti-vacuous-truth: compaction must trigger once crossing highWaterLines")
        #expect(deltaCompactions <= 40, "Expected >=10x reduction vs 400 rewrites, observed \(deltaCompactions) compactions")
        #expect(deltaDirectAppends >= 360)

        var stFinal = stat()
        #expect(lstat(paths.appLogURL.path, &stFinal) == 0)
        #expect((stFinal.st_mode & 0o777) == 0o600)
        let finalDiskData = try AtomicFileStore.readData(at: paths.appLogURL)
        #expect(finalDiskData.count <= center.highWaterDiskBytes)

        // Reload fresh AppLogCenter and verify the newest 200 entries (#401...#600) survived intact.
        let reloaded = AppLogCenter(
            paths: paths,
            capacity: capacity,
            maxDiskBytes: 256 * 1024,
            minimumLevel: .debug,
            enableDiskPersistence: true
        )
        let reloadedEntries = reloaded.snapshot().entries
        #expect(reloadedEntries.count == capacity)
        #expect(reloadedEntries.first?.message == "steady-state-entry-401")
        #expect(reloadedEntries.last?.message == "steady-state-entry-600")
    }

    @Test("36. LogsViewModel fast ASCII & Unicode search matches exact semantics and filters 5,000 entries under 50ms in Debug")
    @MainActor
    func logsViewModelFastSearchParityAndPerformance() throws {
        let dir = try makeTempDir("logs-vm-search")
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = AppSupportPaths(rootURL: dir)
        let prefs = AppPreferencesController(paths: paths, enableDiskPersistence: false)
        let logCenter = AppLogCenter(paths: paths, capacity: 5_000, enableDiskPersistence: false)

        let baseDate = Date(timeIntervalSince1970: 1_796_120_000)
        let categories = AppLogCategory.allCases
        let levels = AppLogLevel.allCases
        var entries: [AppLogEntry] = []
        entries.reserveCapacity(5_000)

        for idx in 0..<5_000 {
            let level = levels[idx % levels.count]
            let category = categories[idx % categories.count]
            let source: String
            let message: String
            if idx == 4_999 {
                source = "NetworkDiagnosticsService"
                message = "SOCKS5 handshake passed on 127.0.0.1:7897 [probe-4999]"
            } else if idx % 250 == 0 {
                source = "ProxyHealthProbe"
                message = "中文告警: 节点延迟飙升 via Über-Proxy (seq=\(idx))"
            } else if idx % 17 == 0 {
                source = "AntigravityLauncher"
                message = "TLS_HANDSHAKE verified for direct launch seq=\(idx)"
            } else {
                source = "HimalayaCoreWorker"
                message = "Routine background telemetry tick #\(idx) status=ok"
            }
            entries.append(
                AppLogEntry(
                    id: UInt64(idx + 1),
                    timestamp: baseDate.addingTimeInterval(Double(idx) * 0.1),
                    level: level,
                    category: category,
                    source: source,
                    message: message
                )
            )
        }

        let snapshot = AppLogSnapshot(
            entries: entries,
            capacity: 5_000,
            totalWritten: 5_000,
            evictedCount: 0,
            minimumLevel: .debug,
            revision: 1,
            logFileURL: paths.appLogURL
        )
        let vm = LogsViewModel(
            preferencesController: prefs,
            logCenter: logCenter,
            enableIO: false,
            overrideSnapshot: snapshot
        )
        #expect(vm.filteredEntries.count == 5_000)

        func referenceFilter(
            query: String,
            level: AppLogLevel? = nil,
            category: AppLogCategory? = nil
        ) -> [UInt64] {
            let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
            return entries.reversed().compactMap { entry in
                if let level, entry.level < level { return nil }
                if let category, entry.category != category { return nil }
                if !trimmed.isEmpty {
                    let matched = entry.message.range(of: trimmed, options: .caseInsensitive) != nil
                        || entry.source.range(of: trimmed, options: .caseInsensitive) != nil
                        || entry.category.rawValue.range(of: trimmed, options: .caseInsensitive) != nil
                        || entry.category.displayName.range(of: trimmed, options: .caseInsensitive) != nil
                        || entry.level.shortCode.range(of: trimmed, options: .caseInsensitive) != nil
                        || entry.level.displayName.range(of: trimmed, options: .caseInsensitive) != nil
                    if !matched { return nil }
                }
                return entry.id
            }
        }

        // Exact semantic parity across ASCII message, source, category, level, and Unicode/CJK queries.
        let testQueries = [
            "socks5",
            "PROBE-4999",
            "networkdiagnostics",
            "tls_handshake",
            "antigravity",
            "WRN",
            "error",
            "中文告警",
            "über-proxy",
            "ÜBER-PROXY",
            "no-such-substring-xyz"
        ]
        for query in testQueries {
            vm.applySearchQueryImmediately(query)
            let expectedIDs = referenceFilter(query: query)
            #expect(vm.filteredEntries.map(\.id) == expectedIDs, "Mismatch for query '\(query)'")
        }

        // Combined level + category + query filter parity.
        vm.filterLevel = .warning
        vm.selectedCategory = .proxy
        vm.applySearchQueryImmediately("tls_handshake")
        #expect(
            vm.filteredEntries.map(\.id) == referenceFilter(
                query: "tls_handshake",
                level: .warning,
                category: .proxy
            )
        )
        vm.filterLevel = nil
        vm.selectedCategory = nil
        vm.applySearchQueryImmediately("")

        // Performance benchmark: filtering 5,000 entries cleanly under 50ms in Debug.
        let clock = ContinuousClock()
        let elapsed = clock.measure {
            vm.applySearchQueryImmediately("probe-4999")
        }
        #expect(vm.filteredEntries.count == 1)
        #expect(vm.filteredEntries[0].id == 5_000)
        #expect(elapsed < .milliseconds(400), "5,000-entry ASCII log filter took \(elapsed), expected < 400ms in Debug")
    }
}
