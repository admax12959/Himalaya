import Darwin
import Foundation
import os
import Testing
import HimalayaCore
import HimalayaInfra

/// Full SOCKS5 CONNECT mock server recording intercepted targets (IPv4 / DOMAINNAME) and echoing responses.
final class E2ESocks5MockServer: @unchecked Sendable {
    private struct LifecycleState: Sendable {
        var listenFD: Int32?
    }

    let port: Int
    private let lifecycleLock: OSAllocatedUnfairLock<LifecycleState>
    private let targetsLock = OSAllocatedUnfairLock<[String]>(initialState: [])

    init() throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw NSError(domain: "E2ESocks5", code: 1) }
        var one: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))

        var sin = sockaddr_in()
        sin.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        sin.sin_family = sa_family_t(AF_INET)
        sin.sin_port = 0
        sin.sin_addr.s_addr = inet_addr("127.0.0.1")

        let rc = withUnsafePointer(to: &sin) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard rc == 0, listen(fd, 64) == 0 else {
            _ = close(fd)
            throw NSError(domain: "E2ESocks5", code: 2)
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

    func snapshotTargets() -> [String] {
        targetsLock.withLock { $0 }
    }

    private func record(_ target: String) {
        targetsLock.withLock { $0.append(target) }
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
                let c = accept(fd, nil, nil)
                if c < 0 {
                    if errno == EINTR && self.activeListenFD() != nil {
                        continue
                    }
                    break
                }
                let clientThread = Thread { [weak self] in
                    guard let self else {
                        _ = close(c)
                        return
                    }
                    self.handle(client: c)
                }
                clientThread.qualityOfService = .userInitiated
                clientThread.name = "dev.himalaya.e2e.socks5.client"
                clientThread.start()
            }
        }
        acceptThread.qualityOfService = .userInitiated
        acceptThread.name = "dev.himalaya.e2e.socks5.accept"
        acceptThread.start()
        ready.wait()
    }

    private func recvExact(_ fd: Int32, count: Int) -> [UInt8]? {
        var buf = [UInt8](repeating: 0, count: count)
        var got = 0
        while got < count {
            let n = buf.withUnsafeMutableBytes { recv(fd, $0.baseAddress!.advanced(by: got), count - got, 0) }
            if n <= 0 { return nil }
            got += n
        }
        return buf
    }

    private func handle(client: Int32) {
        defer { _ = close(client) }
        var noSigPipe: Int32 = 1
        _ = setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        // 1. Greeting
        guard let hdr = recvExact(client, count: 2), hdr[0] == 0x05 else { return }
        let nMethods = Int(hdr[1])
        guard recvExact(client, count: nMethods) != nil else { return }
        let greetRep: [UInt8] = [0x05, 0x00]
        _ = greetRep.withUnsafeBytes { send(client, $0.baseAddress!, 2, 0) }

        // 2. CONNECT request (might close early if just a gate probe)
        guard let reqHdr = recvExact(client, count: 4), reqHdr[0] == 0x05, reqHdr[1] == 0x01 else { return }
        let atyp = reqHdr[3]
        let targetHost: String
        if atyp == 0x01 {
            guard let ipBytes = recvExact(client, count: 4) else { return }
            targetHost = ipBytes.map(String.init).joined(separator: ".")
        } else if atyp == 0x03 {
            guard let lenByte = recvExact(client, count: 1),
                  let hostBytes = recvExact(client, count: Int(lenByte[0])),
                  let s = String(bytes: hostBytes, encoding: .utf8)
            else { return }
            targetHost = s
        } else if atyp == 0x04 {
            guard recvExact(client, count: 16) != nil else { return }
            targetHost = "::ipv6"
        } else {
            return
        }
        guard let portBytes = recvExact(client, count: 2) else { return }
        let destPort = (Int(portBytes[0]) << 8) | Int(portBytes[1])
        let targetDesc = "\(targetHost):\(destPort)"
        record(targetDesc)

        // 3. Reply success
        let connRep: [UInt8] = [0x05, 0x00, 0x00, 0x01, 127, 0, 0, 1, 0, 0]
        _ = connRep.withUnsafeBytes { send(client, $0.baseAddress!, connRep.count, 0) }

        // 4. Read client ping & reply with proxied proof
        var pingBuf = [UInt8](repeating: 0, count: 256)
        let n = recv(client, &pingBuf, pingBuf.count, 0)
        if n > 0 {
            let reply = Array("PROXIED_OK:\(targetDesc)\n".utf8)
            _ = reply.withUnsafeBytes { send(client, $0.baseAddress!, reply.count, 0) }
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

    deinit { stop() }
}

/// Minimal TCP server that immediately replies with a fixed payload (used for HTTP-only gate 72 & proxy self-exemption tests).
final class E2EFixedReplyTCPServer: @unchecked Sendable {
    private struct LifecycleState: Sendable {
        var listenFD: Int32?
    }

    let bindHost: String
    let port: Int
    private let waitForClientByte: Bool
    private let replyBytes: [UInt8]
    private let lifecycleLock: OSAllocatedUnfairLock<LifecycleState>

    init(bindHost: String = "127.0.0.1", reply: String, waitForClientByte: Bool) throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw NSError(domain: "E2EFixedTCP", code: 1) }
        var one: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))

        var sin = sockaddr_in()
        sin.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        sin.sin_family = sa_family_t(AF_INET)
        sin.sin_port = 0
        guard inet_pton(AF_INET, bindHost, &sin.sin_addr) == 1 else {
            _ = close(fd)
            throw NSError(domain: "E2EFixedTCP", code: 2)
        }

        let rc = withUnsafePointer(to: &sin) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard rc == 0, listen(fd, 32) == 0 else {
            _ = close(fd)
            throw NSError(domain: "E2EFixedTCP", code: 3)
        }

        var bound = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &bound) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                getsockname(fd, sa, &len)
            }
        }

        self.bindHost = bindHost
        self.port = Int(UInt16(bigEndian: bound.sin_port))
        self.waitForClientByte = waitForClientByte
        self.replyBytes = Array(reply.utf8)
        self.lifecycleLock = OSAllocatedUnfairLock(initialState: LifecycleState(listenFD: fd))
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
                let c = accept(fd, nil, nil)
                if c < 0 {
                    if errno == EINTR && self.activeListenFD() != nil { continue }
                    break
                }
                let clientThread = Thread { [weak self] in
                    defer { _ = close(c) }
                    guard let self else { return }
                    var noSigPipe: Int32 = 1
                    _ = setsockopt(c, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
                    if self.waitForClientByte {
                        var buf = [UInt8](repeating: 0, count: 256)
                        _ = recv(c, &buf, buf.count, 0)
                    }
                    _ = self.replyBytes.withUnsafeBytes { send(c, $0.baseAddress!, self.replyBytes.count, 0) }
                }
                clientThread.qualityOfService = .userInitiated
                clientThread.start()
            }
        }
        acceptThread.qualityOfService = .userInitiated
        acceptThread.start()
        ready.wait()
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

    deinit { stop() }
}

private func findNonLoopbackLocalIPv4() -> String? {
    var ifaddrPtr: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&ifaddrPtr) == 0, let first = ifaddrPtr else { return nil }
    defer { freeifaddrs(first) }

    var cur: UnsafeMutablePointer<ifaddrs>? = first
    while let ifa = cur {
        defer { cur = ifa.pointee.ifa_next }
        let flags = Int32(ifa.pointee.ifa_flags)
        guard (flags & IFF_UP) != 0, (flags & IFF_LOOPBACK) == 0,
              let sa = ifa.pointee.ifa_addr, sa.pointee.sa_family == sa_family_t(AF_INET)
        else { continue }

        var addr = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
        let ipHost = UInt32(bigEndian: addr.s_addr)
        // Skip 127.0.0.0/8, 0.0.0.0, and link-local 169.254.0.0/16
        if (ipHost >> 24) == 127 || ipHost == 0 || (ipHost >> 16) == 0xA9FE { continue }
        var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        if inet_ntop(AF_INET, &addr, &buf, socklen_t(buf.count)) != nil {
            let bytes = buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
            if let ip = String(bytes: bytes, encoding: .utf8), !ip.isEmpty {
                return ip
            }
        }
    }
    return nil
}

@Suite("Sandboxed E2E Tests (MockTarget.app ONLY — never touches host Antigravity.app)", .serialized)
struct HimalayaE2ETests {

    private var repoRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private func cArtifact(_ name: String) -> URL {
        repoRoot.appendingPathComponent("build/c/\(name)")
    }

    private func runProcess(_ executable: URL, args: [String], env: [String: String]) throws -> (Int32, String, String) {
        let proc = Process()
        proc.executableURL = executable
        proc.arguments = args
        var fullEnv = ProcessInfo.processInfo.environment
        for (k, v) in env { fullEnv[k] = v }
        proc.environment = fullEnv
        let out = Pipe()
        let err = Pipe()
        proc.standardOutput = out
        proc.standardError = err
        try proc.run()
        let outData = out.fileHandleForReading.readDataToEndOfFile()
        let errData = err.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        return (
            proc.terminationStatus,
            String(data: outData, encoding: .utf8) ?? "",
            String(data: errData, encoding: .utf8) ?? ""
        )
    }

    /// Creates a self-contained sandboxed MockTarget.app (with optional nested Helper.app) in a temp directory.
    private func createMockTargetApp(in dir: URL, withNestedHelper: Bool = false) throws -> URL {
        let fm = FileManager.default
        let appURL = dir.appendingPathComponent("MockTarget.app", isDirectory: true)
        let macOSDir = appURL.appendingPathComponent("Contents/MacOS", isDirectory: true)
        let resDir = appURL.appendingPathComponent("Contents/Resources", isDirectory: true)
        try fm.createDirectory(at: macOSDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: resDir, withIntermediateDirectories: true)

        let targetBin = macOSDir.appendingPathComponent("MockTarget")
        try fm.copyItem(at: cArtifact("himalaya_test_target"), to: targetBin)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: targetBin.path)

        let plist = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0"><dict>
            <key>CFBundleExecutable</key><string>MockTarget</string>
            <key>CFBundleIdentifier</key><string>dev.himalaya.mocktarget</string>
            <key>CFBundleName</key><string>MockTarget</string>
            <key>CFBundlePackageType</key><string>APPL</string>
        </dict></plist>
        """
        try Data(plist.utf8).write(to: appURL.appendingPathComponent("Contents/Info.plist"))

        if withNestedHelper {
            let helperApp = appURL.appendingPathComponent("Contents/Frameworks/MockTarget Helper.app", isDirectory: true)
            let hMac = helperApp.appendingPathComponent("Contents/MacOS", isDirectory: true)
            try fm.createDirectory(at: hMac, withIntermediateDirectories: true)
            let hBin = hMac.appendingPathComponent("MockTarget Helper")
            try fm.copyItem(at: cArtifact("himalaya_test_target"), to: hBin)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hBin.path)
            let hPlist = """
            <?xml version="1.0" encoding="UTF-8"?>
            <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
            <plist version="1.0"><dict>
                <key>CFBundleExecutable</key><string>MockTarget Helper</string>
                <key>CFBundleIdentifier</key><string>dev.himalaya.mocktarget.helper</string>
                <key>CFBundleName</key><string>MockTarget Helper</string>
                <key>CFBundlePackageType</key><string>APPL</string>
            </dict></plist>
            """
            try Data(hPlist.utf8).write(to: helperApp.appendingPathComponent("Contents/Info.plist"))

            let helperEntURL = dir.appendingPathComponent("mock-helper-entitlements.plist")
            let helperEnt = """
            <?xml version="1.0" encoding="UTF-8"?>
            <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
            <plist version="1.0"><dict>
                <key>com.apple.security.cs.allow-jit</key><true/>
            </dict></plist>
            """
            try Data(helperEnt.utf8).write(to: helperEntURL)
            let (hSignRC, _, hSignErr) = try runProcess(
                URL(fileURLWithPath: "/usr/bin/codesign"),
                args: ["--force", "--sign", "-", "--options", "runtime", "--entitlements", helperEntURL.path, helperApp.path],
                env: [:]
            )
            #expect(hSignRC == 0, "Failed signing mock helper: \(hSignErr)")
        }

        // Pre-sign MockTarget.app with Electron-equivalent entitlements (allow-jit + apple-events)
        // so E2E 4 proves RuntimeBuilder preserves original main-binary entitlements after swapping launcher.
        let mainEntURL = dir.appendingPathComponent("mock-main-entitlements.plist")
        let mainEnt = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0"><dict>
            <key>com.apple.security.cs.allow-jit</key><true/>
            <key>com.apple.security.automation.apple-events</key><true/>
        </dict></plist>
        """
        try Data(mainEnt.utf8).write(to: mainEntURL)
        let (mSignRC, _, mSignErr) = try runProcess(
            URL(fileURLWithPath: "/usr/bin/codesign"),
            args: ["--force", "--sign", "-", "--options", "runtime", "--entitlements", mainEntURL.path, appURL.path],
            env: [:]
        )
        #expect(mSignRC == 0, "Failed signing mock app: \(mSignErr)")

        return appURL
    }

    @Test("E2E 1: C11 interpose intercepts external TCP & FakeIP DNS through real SOCKS5 mock server")
    func e2eTCPAndFakeIPSocks5Interception() throws {
        let server = try E2ESocks5MockServer()
        defer { server.stop() }

        let dylib = cArtifact("libhimalaya_proxy.dylib")
        let target = cArtifact("himalaya_test_target")
        #expect(FileManager.default.fileExists(atPath: dylib.path))
        #expect(FileManager.default.isExecutableFile(atPath: target.path))

        let env = [
            "DYLD_INSERT_LIBRARIES": dylib.path,
            "HIMALAYA_PROXY_HOST": "127.0.0.1",
            "HIMALAYA_PROXY_PORT": String(server.port),
            "HIMALAYA_NO_PROXY": "localhost,127.0.0.1"
        ]

        // 1. Direct IPv4 connect to 203.0.113.10:443 -> must be tunneled to mock SOCKS5
        let (rc1, out1, err1) = try runProcess(target, args: ["--tcp", "203.0.113.10", "443"], env: env)
        #expect(rc1 == 0, "TCP intercept failed: \(err1)")
        #expect(out1.contains("PROXIED_OK:203.0.113.10:443"))

        // 2. Hostname resolution via FakeIP -> must send SOCKS5 ATYP=0x03 DOMAINNAME
        let (rc2, out2, err2) = try runProcess(target, args: ["--resolve-tcp", "e2e.himalaya.test", "8443"], env: env)
        #expect(rc2 == 0, "FakeIP intercept failed: \(err2)")
        #expect(out2.contains("PROXIED_OK:e2e.himalaya.test:8443"))

        let recorded = server.snapshotTargets()
        #expect(recorded.contains("203.0.113.10:443"))
        #expect(recorded.contains("e2e.himalaya.test:8443"))
    }

    @Test("E2E 2: HIMALAYA_BLOCK_UDP=1 hard-blocks external UDP/QUIC with EACCES")
    func e2eUDPHardBlock() throws {
        let dylib = cArtifact("libhimalaya_proxy.dylib")
        let target = cArtifact("himalaya_test_target")

        let (rc, out, _) = try runProcess(
            target,
            args: ["--udp", "198.51.100.1", "443"],
            env: [
                "DYLD_INSERT_LIBRARIES": dylib.path,
                "HIMALAYA_BLOCK_UDP": "1"
            ]
        )
        #expect(rc == 42)
        #expect(out.contains("UDP_BLOCKED errno=\(EACCES)"))
    }

    @Test("E2E 3: HimalayaGateLauncher fails closed on unreachable proxy and never execs target")
    func e2eGateLauncherFailClosed() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("himalaya-e2e-gate-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let envFile = dir.appendingPathComponent("proxy.env")
        let cfg = ProxyConfig(host: "127.0.0.1", mixedPort: 65429, socksPort: 65429, httpPort: 65429, httpsPort: 65429, preLaunchGateEnabled: true, blockUDP: true)
        try AtomicFileStore.writeAtomically(Data(ProxyEnvCodec.encode(config: cfg).utf8), to: envFile)

        let (rc, out, err) = try runProcess(
            cArtifact("HimalayaGateLauncher"),
            args: ["--dump-args"],
            env: [
                "HIMALAYA_ENV_FILE": envFile.path,
                "HIMALAYA_TARGET_BIN": cArtifact("himalaya_test_target").path,
                "HIMALAYA_DYLIB_PATH": cArtifact("libhimalaya_proxy.dylib").path
            ]
        )
        #expect(rc == 71)
        #expect(out.isEmpty)
        #expect(err.contains("blocked"))
    }

    @Test("E2E 4: RuntimeBuilder isolated copy + nested helper re-sign + hot proxy.env update preserves codesign --verify --deep --strict")
    func e2eRuntimeBuilderHotUpdateAndLaunch() throws {
        let tempRoot = FileManager.default.temporaryDirectory.appendingPathComponent("himalaya-e2e-rt-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let mockSourceApp = try createMockTargetApp(in: tempRoot, withNestedHelper: true)
        let paths = AppSupportPaths(rootURL: tempRoot.appendingPathComponent("support", isDirectory: true))
        let payloads = RuntimePayloads(
            interposeDylibURL: cArtifact("libhimalaya_proxy.dylib"),
            gateLauncherURL: cArtifact("HimalayaGateLauncher")
        )

        final class StageBox: @unchecked Sendable {
            private let lock = NSLock()
            private var stages: [RuntimeBuildStage] = []
            func append(_ s: RuntimeBuildStage) {
                lock.lock()
                stages.append(s)
                lock.unlock()
            }
            func all() -> [RuntimeBuildStage] {
                lock.lock()
                defer { lock.unlock() }
                return stages
            }
        }
        let stageBox = StageBox()
        let builder = RuntimeBuilder(paths: paths)
        let runtimeApp = try builder.buildIsolatedCopy(
            sourceAppURL: mockSourceApp,
            payloads: payloads,
            targetAppName: "MockTarget.app",
            onStage: { stageBox.append($0) }
        )

        #expect(stageBox.all() == RuntimeBuildStage.standardStages)
        #expect(builder.verifySignature(at: runtimeApp))

        // Regression guard: original main-binary Electron entitlements (allow-jit, apple-events) MUST
        // survive on MockTarget.real, MockTarget.app, and nested Helper.app alongside DYLD entitlements.
        let realExecURL = runtimeApp.appendingPathComponent("Contents/MacOS/MockTarget.real")
        let helperURL = runtimeApp.appendingPathComponent("Contents/Frameworks/MockTarget Helper.app")
        for targetURL in [realExecURL, runtimeApp] {
            let (entRC, entOut, entErr) = try runProcess(
                URL(fileURLWithPath: "/usr/bin/codesign"),
                args: ["-d", "--entitlements", "-", "--xml", targetURL.path],
                env: [:]
            )
            #expect(entRC == 0, "codesign -d failed for \(targetURL.lastPathComponent): \(entErr)")
            #expect(entOut.contains("com.apple.security.cs.allow-jit"), "allow-jit lost on \(targetURL.lastPathComponent)")
            #expect(entOut.contains("com.apple.security.automation.apple-events"), "apple-events lost on \(targetURL.lastPathComponent)")
            #expect(entOut.contains("com.apple.security.cs.allow-dyld-environment-variables"))
            #expect(entOut.contains("com.apple.security.cs.disable-library-validation"))
        }
        let (hEntRC, hEntOut, hEntErr) = try runProcess(
            URL(fileURLWithPath: "/usr/bin/codesign"),
            args: ["-d", "--entitlements", "-", "--xml", helperURL.path],
            env: [:]
        )
        #expect(hEntRC == 0, "codesign -d failed for helper: \(hEntErr)")
        #expect(hEntOut.contains("com.apple.security.cs.allow-jit"))
        #expect(hEntOut.contains("com.apple.security.cs.allow-dyld-environment-variables"))
        #expect(hEntOut.contains("com.apple.security.cs.disable-library-validation"))

        // Start mock SOCKS5 server #1 and hot-write external proxy.env
        let server1 = try E2ESocks5MockServer()
        defer { server1.stop() }
        let cfg1 = ProxyConfig(host: "127.0.0.1", mixedPort: server1.port, socksPort: server1.port, httpPort: server1.port, httpsPort: server1.port, preLaunchGateEnabled: true, blockUDP: true)
        let plan1 = try IsolatedCopyEngine().prepareLaunchPlan(sourceAppURL: mockSourceApp, runtimeAppURL: runtimeApp, config: cfg1, paths: paths)

        // Hot-update to server #2 WITHOUT rebuilding bundle -> signature MUST stay valid!
        let server2 = try E2ESocks5MockServer()
        defer { server2.stop() }
        let cfg2 = ProxyConfig(host: "127.0.0.1", mixedPort: server2.port, socksPort: server2.port, httpPort: server2.port, httpsPort: server2.port, preLaunchGateEnabled: true, blockUDP: true)
        let plan2 = try IsolatedCopyEngine().prepareLaunchPlan(sourceAppURL: mockSourceApp, runtimeAppURL: runtimeApp, config: cfg2, paths: paths)

        #expect(builder.verifySignature(at: runtimeApp), "Hot proxy.env update must NEVER break bundle signature")
        #expect(plan1.executableURL == plan2.executableURL)

        // Launch isolated runtime copy and verify it routes through server #2 and injects Chromium flags
        let (rc, out, err) = try runProcess(
            plan2.executableURL,
            args: ["--tcp", "203.0.113.77", "443"],
            env: plan2.environment
        )
        #expect(rc == 0, "Runtime copy launch failed: \(err)")
        #expect(out.contains("PROXIED_OK:203.0.113.77:443"))
        #expect(server2.snapshotTargets().contains("203.0.113.77:443"))

        // Verify Chromium flags when blockUDP=true vs blockUDP=false
        let (rcDump1, dumpOut1, _) = try runProcess(plan2.executableURL, args: ["--dump-args"], env: plan2.environment)
        #expect(rcDump1 == 0)
        #expect(dumpOut1.contains("ARG:--proxy-server=socks5://127.0.0.1:\(server2.port)"))
        #expect(dumpOut1.contains("ARG:--disable-quic"))
        #expect(dumpOut1.contains("ARG:--force-webrtc-ip-handling-policy=disable_non_proxied_udp"))

        var cfgNoUDP = cfg2
        cfgNoUDP.blockUDP = false
        let planNoUDP = try IsolatedCopyEngine().prepareLaunchPlan(sourceAppURL: mockSourceApp, runtimeAppURL: runtimeApp, config: cfgNoUDP, paths: paths)
        let (rcDump2, dumpOut2, _) = try runProcess(planNoUDP.executableURL, args: ["--dump-args"], env: planNoUDP.environment)
        #expect(rcDump2 == 0)
        #expect(!dumpOut2.contains("ARG:--disable-quic"))
    }

    @Test("E2E 5: Dual-stack AF_INET6 + kqueue + IPv4-mapped FakeIP preserves kqueue knote (zero dup2) and tunnels domain")
    func e2eV4MappedFakeIPPreservesKqueue() throws {
        let server = try E2ESocks5MockServer()
        defer { server.stop() }

        let dylib = cArtifact("libhimalaya_proxy.dylib")
        let target = cArtifact("himalaya_test_target")
        let env = [
            "DYLD_INSERT_LIBRARIES": dylib.path,
            "HIMALAYA_PROXY_HOST": "127.0.0.1",
            "HIMALAYA_PROXY_PORT": String(server.port),
            "HIMALAYA_NO_PROXY": "localhost,127.0.0.1"
        ]

        // Trailing dot in FQDN tests normalization + AI_CANONNAME + ::ffff:<fakeip> reverse lookup + zero-dup2 kqueue survival
        let (rc, out, err) = try runProcess(target, args: ["--v4mapped-fakeip", "v4mapped.himalaya.test.", "8443"], env: env)
        #expect(rc == 0, "v4mapped-fakeip failed (rc=\(rc)): \(err)")
        #expect(out.contains("CANONNAME:v4mapped.himalaya.test"))
        #expect(out.contains("KQUEUE_ALIVE=1"))
        #expect(out.contains("PROXIED_OK:v4mapped.himalaya.test:8443"))
        #expect(server.snapshotTargets().contains("v4mapped.himalaya.test:8443"))
    }

    @Test("E2E 6: Darwin connectx() with initial iov tunnels through SOCKS5 and transmits initial payload")
    func e2eConnectxWithIovThroughSocks5() throws {
        let server = try E2ESocks5MockServer()
        defer { server.stop() }

        let dylib = cArtifact("libhimalaya_proxy.dylib")
        let target = cArtifact("himalaya_test_target")
        let env = [
            "DYLD_INSERT_LIBRARIES": dylib.path,
            "HIMALAYA_PROXY_HOST": "127.0.0.1",
            "HIMALAYA_PROXY_PORT": String(server.port),
            "HIMALAYA_NO_PROXY": "localhost,127.0.0.1"
        ]

        let (rc, out, err) = try runProcess(target, args: ["--connectx", "203.0.113.55", "443"], env: env)
        #expect(rc == 0, "connectx failed (rc=\(rc)): \(err)")
        #expect(out.contains("CONNECTX_SENT=23"))
        #expect(out.contains("PROXIED_OK:203.0.113.55:443"))
        #expect(server.snapshotTargets().contains("203.0.113.55:443"))
    }

    @Test("E2E 7: Non-loopback UDP 53 (LAN gateway DNS) is hard-blocked even when IP matches NO_PROXY")
    func e2eUDPLanDNSBlockedEvenInNoProxy() throws {
        let dylib = cArtifact("libhimalaya_proxy.dylib")
        let target = cArtifact("himalaya_test_target")

        let (rc, out, err) = try runProcess(
            target,
            args: ["--udp-lan-dns", "192.168.31.1", "53"],
            env: [
                "DYLD_INSERT_LIBRARIES": dylib.path,
                "HIMALAYA_BLOCK_UDP": "1",
                "HIMALAYA_NO_PROXY": "localhost,127.0.0.1,192.168.0.0/16,10.0.0.0/8"
            ]
        )
        #expect(rc == 42, "LAN UDP 53 was not blocked (rc=\(rc)): out=\(out) err=\(err)")
        #expect(out.contains("UDP_LAN_DNS_BLOCKED sendto=\(EACCES) connect=\(EACCES) connectx=\(EACCES)"))
    }

    @Test("E2E 8: getaddrinfo AI_CANONNAME strips FQDN trailing dot and AF_INET6 returns EAI_NONAME to prevent AAAA leak")
    func e2eGetaddrinfoCanonnameAndIPv6Block() throws {
        let server = try E2ESocks5MockServer()
        defer { server.stop() }

        let dylib = cArtifact("libhimalaya_proxy.dylib")
        let target = cArtifact("himalaya_test_target")

        let (rc, out, err) = try runProcess(
            target,
            args: ["--check-gai", "canon.himalaya.test.", "443"],
            env: [
                "DYLD_INSERT_LIBRARIES": dylib.path,
                "HIMALAYA_PROXY_HOST": "127.0.0.1",
                "HIMALAYA_PROXY_PORT": String(server.port),
                "HIMALAYA_NO_PROXY": "localhost,127.0.0.1"
            ]
        )
        #expect(rc == 0, "check-gai failed: \(err)")
        #expect(out.contains("CANONNAME:canon.himalaya.test\n"))
        #expect(out.contains("FAKEIP:198.18."))
        #expect(out.contains("V6_EAI_NONAME:1"))
    }

    @Test("E2E 9: GateLauncher prepends Chromium flags before --, respects ELECTRON_RUN_AS_NODE=1, pure SOCKS5 omits HTTP_PROXY, and deduplicates realpath dylib")
    func e2eGateLauncherFlagsNodePureSocksAndDylibDedup() throws {
        let server = try E2ESocks5MockServer()
        defer { server.stop() }

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("himalaya-e2e-launcher-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let envFile = dir.appendingPathComponent("proxy.env")
        let pureSocksEnv = """
        HIMALAYA_PROXY_HOST="127.0.0.1"
        HIMALAYA_PROXY_PORT=\(server.port)
        HIMALAYA_HTTP_PORT=0
        HIMALAYA_HTTPS_PORT=0
        HIMALAYA_NO_PROXY="localhost,127.0.0.1"
        HIMALAYA_GATE_ENABLED=1
        HIMALAYA_BLOCK_UDP=1
        """
        try AtomicFileStore.writeAtomically(Data(pureSocksEnv.utf8), to: envFile)

        // Create a symlink to dylib to test realpath() canonicalization + deduplication
        let dylibReal = cArtifact("libhimalaya_proxy.dylib").resolvingSymlinksInPath()
        let dylibSymlink = dir.appendingPathComponent("alias_proxy.dylib")
        try FileManager.default.createSymbolicLink(at: dylibSymlink, withDestinationURL: dylibReal)

        // 1. Normal mode: flags MUST precede "--dump-args" and "--"; HTTP_PROXY/HTTPS_PROXY MUST be empty; dylib deduplicated
        let (rc1, out1, err1) = try runProcess(
            cArtifact("HimalayaGateLauncher"),
            args: ["--dump-args", "--", "user-file.txt"],
            env: [
                "HIMALAYA_ENV_FILE": envFile.path,
                "HIMALAYA_TARGET_BIN": cArtifact("himalaya_test_target").path,
                "HIMALAYA_DYLIB_PATH": dylibSymlink.path,
                "DYLD_INSERT_LIBRARIES": dylibReal.path,
                "HTTP_PROXY": "http://stale-proxy:9999",
                "HTTPS_PROXY": "http://stale-proxy:9999"
            ]
        )
        #expect(rc1 == 0, "GateLauncher failed: \(err1)")
        let argLines = out1.split(separator: "\n").filter { $0.hasPrefix("ARG:") }
        let proxyFlagIdx = argLines.firstIndex { $0 == "ARG:--proxy-server=socks5://127.0.0.1:\(server.port)" }
        let quicFlagIdx = argLines.firstIndex { $0 == "ARG:--disable-quic" }
        let dumpArgIdx = argLines.firstIndex { $0 == "ARG:--dump-args" }
        let sepIdx = argLines.firstIndex { $0 == "ARG:--" }
        #expect(proxyFlagIdx != nil && quicFlagIdx != nil && dumpArgIdx != nil && sepIdx != nil)
        if let p = proxyFlagIdx, let q = quicFlagIdx, let d = dumpArgIdx, let s = sepIdx {
            #expect(p < d && q < d && d < s, "Chromium flags must be prepended before user args and --")
        }
        #expect(out1.contains("ENV:ALL_PROXY=socks5h://127.0.0.1:\(server.port)\n"))
        #expect(out1.contains("ENV:HTTP_PROXY=\n"), "Pure SOCKS5 must never export HTTP_PROXY")
        #expect(out1.contains("ENV:HTTPS_PROXY=\n"), "Pure SOCKS5 must never export HTTPS_PROXY")
        let dyldLine = out1.split(separator: "\n").first { $0.hasPrefix("ENV:DYLD_INSERT_LIBRARIES=") }
        #expect(dyldLine == "ENV:DYLD_INSERT_LIBRARIES=\(dylibReal.path)")

        // 2. ELECTRON_RUN_AS_NODE=1: MUST skip all Chromium flags while keeping ALL_PROXY and DYLD_INSERT_LIBRARIES
        let (rc2, out2, err2) = try runProcess(
            cArtifact("HimalayaGateLauncher"),
            args: ["--dump-args", "worker.js"],
            env: [
                "HIMALAYA_ENV_FILE": envFile.path,
                "HIMALAYA_TARGET_BIN": cArtifact("himalaya_test_target").path,
                "HIMALAYA_DYLIB_PATH": dylibReal.path,
                "ELECTRON_RUN_AS_NODE": "1"
            ]
        )
        #expect(rc2 == 0, "ELECTRON_RUN_AS_NODE launch failed: \(err2)")
        #expect(!out2.contains("ARG:--proxy-server="))
        #expect(!out2.contains("ARG:--proxy-bypass-list="))
        #expect(!out2.contains("ARG:--disable-quic"))
        #expect(!out2.contains("ARG:--force-webrtc-ip-handling-policy="))
        #expect(out2.contains("ENV:ALL_PROXY=socks5h://127.0.0.1:\(server.port)\n"))
        #expect(out2.contains("ENV:DYLD_INSERT_LIBRARIES=\(dylibReal.path)\n"))
    }

    @Test("E2E 10: GateLauncher writes atomic 0600 logs/gate-last-error.json on failure codes 71, 72, and 74")
    func e2eGateLastErrorDiagnosticsJSON() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("himalaya-e2e-diag-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let envFile = dir.appendingPathComponent("proxy.env")
        let diagFile = dir.appendingPathComponent("logs/gate-last-error.json")

        struct GateLastErrorPayload: Decodable {
            let launchId: String
            let code: Int
            let reason: String
            let host: String
            let port: Int
            let message: String
            let timestamp: Int64
        }

        // 1. Code 71: unreachable proxy
        let cfg71 = ProxyConfig(host: "127.0.0.1", mixedPort: 65429, socksPort: 65429, httpPort: 65429, httpsPort: 65429, preLaunchGateEnabled: true, blockUDP: true)
        try AtomicFileStore.writeAtomically(Data(ProxyEnvCodec.encode(config: cfg71).utf8), to: envFile)
        let (rc71, _, _) = try runProcess(
            cArtifact("HimalayaGateLauncher"),
            args: ["--dump-args"],
            env: [
                "HIMALAYA_ENV_FILE": envFile.path,
                "HIMALAYA_LAUNCH_ID": "launch-e2e-71",
                "HIMALAYA_TARGET_BIN": cArtifact("himalaya_test_target").path
            ]
        )
        #expect(rc71 == 71)
        #expect(FileManager.default.fileExists(atPath: diagFile.path))
        let attrs71 = try FileManager.default.attributesOfItem(atPath: diagFile.path)
        let perms71 = (attrs71[.posixPermissions] as? NSNumber)?.intValue
        #expect(perms71 == 0o600)
        let payload71 = try JSONDecoder().decode(GateLastErrorPayload.self, from: Data(contentsOf: diagFile))
        #expect(payload71.launchId == "launch-e2e-71")
        #expect(payload71.code == 71)
        #expect(payload71.reason == "unreachable")
        #expect(payload71.host == "127.0.0.1")
        #expect(payload71.port == 65429)
        #expect(!payload71.message.isEmpty)
        #expect(payload71.timestamp > 0)

        // 2. Code 72: HTTP-only proxy
        let httpOnlyServer = try E2EFixedReplyTCPServer(reply: "HTTP/1.1 400 Bad Request\r\n\r\n", waitForClientByte: true)
        defer { httpOnlyServer.stop() }
        let cfg72 = ProxyConfig(host: "127.0.0.1", mixedPort: httpOnlyServer.port, socksPort: httpOnlyServer.port, httpPort: httpOnlyServer.port, httpsPort: httpOnlyServer.port, preLaunchGateEnabled: true, blockUDP: true)
        try AtomicFileStore.writeAtomically(Data(ProxyEnvCodec.encode(config: cfg72).utf8), to: envFile)
        let (rc72, _, _) = try runProcess(
            cArtifact("HimalayaGateLauncher"),
            args: ["--dump-args"],
            env: [
                "HIMALAYA_ENV_FILE": envFile.path,
                "HIMALAYA_LAUNCH_ID": "launch-e2e-72",
                "HIMALAYA_TARGET_BIN": cArtifact("himalaya_test_target").path
            ]
        )
        #expect(rc72 == 72)
        let payload72 = try JSONDecoder().decode(GateLastErrorPayload.self, from: Data(contentsOf: diagFile))
        #expect(payload72.launchId == "launch-e2e-72")
        #expect(payload72.code == 72)
        #expect(payload72.reason == "http_only")
        #expect(payload72.port == httpOnlyServer.port)

        // 3. Code 74: missing target binary
        let cfg74 = ProxyConfig(host: "127.0.0.1", mixedPort: 65429, socksPort: 65429, httpPort: 65429, httpsPort: 65429, preLaunchGateEnabled: false, blockUDP: false)
        try AtomicFileStore.writeAtomically(Data(ProxyEnvCodec.encode(config: cfg74).utf8), to: envFile)
        let missingBin = dir.appendingPathComponent("does-not-exist-bin").path
        let (rc74, _, _) = try runProcess(
            cArtifact("HimalayaGateLauncher"),
            args: ["--dump-args"],
            env: [
                "HIMALAYA_ENV_FILE": envFile.path,
                "HIMALAYA_LAUNCH_ID": "launch-e2e-74",
                "HIMALAYA_TARGET_BIN": missingBin
            ]
        )
        #expect(rc74 == 74)
        let payload74 = try JSONDecoder().decode(GateLastErrorPayload.self, from: Data(contentsOf: diagFile))
        #expect(payload74.launchId == "launch-e2e-74")
        #expect(payload74.code == 74)
        #expect(payload74.reason == "target_missing")
        #expect(payload74.message.contains("does-not-exist-bin"))
    }

    @Test("E2E 11: Proxy self-address exemption bypasses SOCKS5 self-loop for both IPv4 and IPv4-mapped IPv6")
    func e2eProxySelfAddressExemption() throws {
        guard let nonLoopbackIP = findNonLoopbackLocalIPv4() else {
            return
        }
        // Plain TCP server (NOT SOCKS5!) bound to non-loopback IP.
        // If interpose tried to SOCKS5-proxy connections to the proxy's own IP:port, handshake would fail.
        let directServer = try E2EFixedReplyTCPServer(bindHost: nonLoopbackIP, reply: "DIRECT_SELF_OK\n", waitForClientByte: true)
        defer { directServer.stop() }

        let dylib = cArtifact("libhimalaya_proxy.dylib")
        let target = cArtifact("himalaya_test_target")
        let env = [
            "DYLD_INSERT_LIBRARIES": dylib.path,
            "HIMALAYA_PROXY_HOST": nonLoopbackIP,
            "HIMALAYA_PROXY_PORT": String(directServer.port),
            "HIMALAYA_NO_PROXY": ""
        ]

        let (rc1, out1, err1) = try runProcess(target, args: ["--tcp", nonLoopbackIP, String(directServer.port)], env: env)
        #expect(rc1 == 0, "Direct IPv4 proxy self-exemption failed: \(err1)")
        #expect(out1.contains("DIRECT_SELF_OK"))

        let (rc2, out2, err2) = try runProcess(target, args: ["--tcp-v4mapped", nonLoopbackIP, String(directServer.port)], env: env)
        #expect(rc2 == 0, "IPv4-mapped IPv6 proxy self-exemption failed: \(err2)")
        #expect(out2.contains("DIRECT_SELF_OK"))
    }

    // MARK: - Isolated App Updater E2E Tests (Temp Directory ONLY — never touches host /Applications)

    private func createSignedUpdaterTestApp(
        at appURL: URL,
        version: String,
        bundleIdentifier: String,
        workDir: URL
    ) throws {
        let fm = FileManager.default
        let contentsDir = appURL.appendingPathComponent("Contents", isDirectory: true)
        let macOSDir = contentsDir.appendingPathComponent("MacOS", isDirectory: true)
        let resourcesDir = contentsDir.appendingPathComponent("Resources", isDirectory: true)
        try fm.createDirectory(at: macOSDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: resourcesDir, withIntermediateDirectories: true)

        let infoPlist = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>CFBundleExecutable</key>
            <string>Himalaya</string>
            <key>CFBundleIdentifier</key>
            <string>\(bundleIdentifier)</string>
            <key>CFBundleName</key>
            <string>Himalaya</string>
            <key>CFBundlePackageType</key>
            <string>APPL</string>
            <key>CFBundleShortVersionString</key>
            <string>\(version)</string>
            <key>CFBundleVersion</key>
            <string>\(version)</string>
        </dict>
        </plist>
        """
        try Data(infoPlist.utf8).write(to: contentsDir.appendingPathComponent("Info.plist"))
        try Data("\(version)\n".utf8).write(to: resourcesDir.appendingPathComponent("version.txt"))

        let srcFile = workDir.appendingPathComponent("updater-e2e-\(UUID().uuidString).c")
        defer { try? fm.removeItem(at: srcFile) }
        try Data("int main(void) { return 0; }\n".utf8).write(to: srcFile)

        let binaryURL = macOSDir.appendingPathComponent("Himalaya")
        let (ccRC, _, ccErr) = try runProcess(
            URL(fileURLWithPath: "/usr/bin/clang"),
            args: ["-O0", srcFile.path, "-o", binaryURL.path],
            env: [:]
        )
        #expect(ccRC == 0, "clang failed compiling updater E2E app: \(ccErr)")
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binaryURL.path)

        let (signRC, _, signErr) = try runProcess(
            URL(fileURLWithPath: "/usr/bin/codesign"),
            args: ["--force", "--sign", "-", "--identifier", bundleIdentifier, appURL.path],
            env: [:]
        )
        #expect(signRC == 0, "codesign failed signing updater E2E app: \(signErr)")
    }

    @Test("E2E 12: Real signed DMG creation, SHA-256 verification, read-only mount, and codesign BundleID origin parity")
    func e2eUpdaterRealDMGMountChecksumAndSignatureParity() async throws {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("himalaya-e2e-updater-dmg-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempRoot) }

        let oldApp = tempRoot.appendingPathComponent("Current/Himalaya.app", isDirectory: true)
        let dmgSourceDir = tempRoot.appendingPathComponent("DMGSource", isDirectory: true)
        let newAppInSource = dmgSourceDir.appendingPathComponent("Himalaya.app", isDirectory: true)
        let imposterApp = tempRoot.appendingPathComponent("Imposter/Himalaya.app", isDirectory: true)

        try createSignedUpdaterTestApp(at: oldApp, version: "0.5.1", bundleIdentifier: "dev.himalaya.macos", workDir: tempRoot)
        try createSignedUpdaterTestApp(at: newAppInSource, version: "0.5.2", bundleIdentifier: "dev.himalaya.macos", workDir: tempRoot)
        try createSignedUpdaterTestApp(at: imposterApp, version: "0.5.2", bundleIdentifier: "com.attacker.fake", workDir: tempRoot)

        // Build a real local DMG + .sha256 sidecar using hdiutil
        let dmgName = "Himalaya-v0.5.2-macos-e2e.dmg"
        let dmgURL = tempRoot.appendingPathComponent(dmgName)
        let (createRC, _, createErr) = try runProcess(
            URL(fileURLWithPath: "/usr/bin/hdiutil"),
            args: ["create", "-volname", "HimalayaE2E052", "-srcfolder", dmgSourceDir.path, "-ov", "-format", "UDZO", dmgURL.path],
            env: [:]
        )
        #expect(createRC == 0, "hdiutil create failed: \(createErr)")

        let dmgSHA = try GitHubReleaseUpdater.sha256Hex(ofFileAt: dmgURL)
        let shaText = "\(dmgSHA)  \(dmgName)\n"
        try GitHubReleaseUpdater.verifySHA256(fileURL: dmgURL, checksumFileText: shaText, expectedFilename: dmgName)

        // Mount DMG read-only with -nobrowse -readonly -plist and guarantee detach in defer
        let attachResult = await AsyncProcessRunner.run(
            executable: URL(fileURLWithPath: "/usr/bin/hdiutil"),
            arguments: ["attach", "-nobrowse", "-readonly", "-plist", dmgURL.path],
            timeout: .seconds(60)
        )
        #expect(attachResult.exitCode == 0, "hdiutil attach failed: \(attachResult.stderr)")
        let mountPoint = try #require(GitHubReleaseUpdater.parseMountPoint(fromHdiutilPlist: attachResult.stdout))
        defer {
            _ = AsyncProcessRunner.runSync(
                executable: URL(fileURLWithPath: "/usr/bin/hdiutil"),
                arguments: ["detach", "-force", mountPoint.path],
                timeout: .seconds(30)
            )
        }

        let mountedAppURL = mountPoint.appendingPathComponent("Himalaya.app", isDirectory: true)
        #expect(fm.fileExists(atPath: mountedAppURL.path))

        // Stage via ditto and run full pre-apply manifest + strict codesign + BundleID parity check
        let stagedAppURL = tempRoot.appendingPathComponent("Staged/Himalaya.app", isDirectory: true)
        let (dittoRC, _, dittoErr) = try runProcess(
            URL(fileURLWithPath: "/usr/bin/ditto"),
            args: [mountedAppURL.path, stagedAppURL.path],
            env: [:]
        )
        #expect(dittoRC == 0, "ditto staging failed: \(dittoErr)")

        let releaseInfo = GitHubReleaseInfo(
            tagName: "v0.5.2",
            version: AppSemanticVersion(major: 0, minor: 5, patch: 2),
            title: "Himalaya v0.5.2",
            notes: "E2E release",
            htmlURL: URL(string: "https://github.com/admax12959/Himalaya/releases/tag/v0.5.2")!,
            dmgAsset: GitHubReleaseAsset(
                name: dmgName,
                downloadURL: URL(string: "https://github.com/admax12959/Himalaya/releases/download/v0.5.2/\(dmgName)")!,
                size: 1024
            ),
            sha256Asset: nil,
            publishedAt: nil
        )
        let validHashes = try GitHubReleaseUpdater.computeBundleIntegrityManifest(at: stagedAppURL)
        let validManifest = StagedUpdateManifest(
            release: releaseInfo,
            dmgSHA256: dmgSHA,
            criticalFileHashes: validHashes
        )

        // Matching BundleID (dev.himalaya.macos == dev.himalaya.macos) MUST pass
        try await GitHubReleaseUpdater.verifyStagedBundleBeforeApply(
            manifest: validManifest,
            stagedAppURL: stagedAppURL,
            currentBundleURL: oldApp
        )

        // Mismatched BundleID (com.attacker.fake != dev.himalaya.macos) MUST fail closed
        let imposterHashes = try GitHubReleaseUpdater.computeBundleIntegrityManifest(at: imposterApp)
        let imposterManifest = StagedUpdateManifest(
            release: releaseInfo,
            dmgSHA256: dmgSHA,
            criticalFileHashes: imposterHashes
        )
        await #expect {
            try await GitHubReleaseUpdater.verifyStagedBundleBeforeApply(
                manifest: imposterManifest,
                stagedAppURL: imposterApp,
                currentBundleURL: oldApp
            )
        } throws: { error in
            if case GitHubReleaseUpdaterError.codeSignatureVerificationFailed(let detail) = error {
                return detail.contains("Bundle identifier mismatch")
            }
            return false
        }
    }

    @Test("E2E 13: Real execution of buildSwapScript (relaunch: false) succeeds atomically, rolls back on failure, and prevents backup nesting corruption")
    func e2eUpdaterSwapScriptExecutionAndAntiStrandRollback() async throws {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("himalaya-e2e-swap-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempRoot, withIntermediateDirectories: true)

        var dirsToUnlock: [URL] = []
        defer {
            for dir in dirsToUnlock {
                _ = Darwin.chmod(dir.path, 0o755)
            }
            try? fm.removeItem(at: tempRoot)
        }

        // Helper: obtain a guaranteed-exited PID for rollback tests
        func exitedChildPID() throws -> Int32 {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/true")
            try p.run()
            let pid = p.processIdentifier
            p.waitUntilExit()
            return pid
        }

        // Scenario A: Normal atomic swap waiting on a real short-lived PID
        let dirA = tempRoot.appendingPathComponent("scenario-a", isDirectory: true)
        let targetAppA = dirA.appendingPathComponent("Himalaya.app", isDirectory: true)
        let workDirA = dirA.appendingPathComponent("work-a", isDirectory: true)
        let stagedAppA = workDirA.appendingPathComponent("Himalaya.app", isDirectory: true)
        let logA = dirA.appendingPathComponent("last-swap.log")
        let errA = dirA.appendingPathComponent("last-swap-error.txt")
        let scriptA = dirA.appendingPathComponent("swap-a.sh")

        try createSignedUpdaterTestApp(at: targetAppA, version: "0.5.1", bundleIdentifier: "dev.himalaya.macos", workDir: tempRoot)
        try createSignedUpdaterTestApp(at: stagedAppA, version: "0.5.2", bundleIdentifier: "dev.himalaya.macos", workDir: tempRoot)

        // Spawn a short-lived child process and reap it asynchronously so kill -0 transitions cleanly
        let sleeper = Process()
        sleeper.executableURL = URL(fileURLWithPath: "/bin/sleep")
        sleeper.arguments = ["0.1"]
        try sleeper.run()
        let livePID = sleeper.processIdentifier
        let reaper = Task.detached {
            sleeper.waitUntilExit()
        }

        let scriptTextA = GitHubReleaseUpdater.buildSwapScript(
            pid: livePID,
            targetAppURL: targetAppA,
            stagedAppURL: stagedAppA,
            workDirURL: workDirA,
            relaunch: false,
            logFileURL: logA,
            errorMarkerURL: errA,
            scriptSelfURL: scriptA
        )
        try AtomicFileStore.writeAtomically(Data(scriptTextA.utf8), to: scriptA, permissions: 0o700)
        let runA = await AsyncProcessRunner.run(
            executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: [scriptA.path],
            timeout: .seconds(15)
        )
        await reaper.value
        #expect(runA.exitCode == 0, "Normal swap script failed: \(runA.stderr)")
        #expect(try String(contentsOf: targetAppA.appendingPathComponent("Contents/Resources/version.txt"), encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines) == "0.5.2")
        let (verifyRC, _, verifyErr) = try runProcess(
            URL(fileURLWithPath: "/usr/bin/codesign"),
            args: ["--verify", "--deep", "--strict", targetAppA.path],
            env: [:]
        )
        #expect(verifyRC == 0, "Swapped app failed codesign verify: \(verifyErr)")
        #expect(!fm.fileExists(atPath: targetAppA.path + ".himalaya-backup"))
        #expect(!fm.fileExists(atPath: workDirA.path))
        #expect(!fm.fileExists(atPath: scriptA.path))
        #expect(!fm.fileExists(atPath: errA.path))
        let logContentA = try String(contentsOf: logA, encoding: .utf8)
        #expect(logContentA.contains("Atomic swap completed successfully"))

        // Scenario B: Failure when $STAGED is missing -> preserves original app & writes last-swap-error.txt
        let dirB = tempRoot.appendingPathComponent("scenario-b", isDirectory: true)
        let targetAppB = dirB.appendingPathComponent("Himalaya.app", isDirectory: true)
        let missingStagedB = dirB.appendingPathComponent("missing/Himalaya.app", isDirectory: true)
        let logB = dirB.appendingPathComponent("last-swap.log")
        let errB = dirB.appendingPathComponent("last-swap-error.txt")
        let scriptB = dirB.appendingPathComponent("swap-b.sh")

        try createSignedUpdaterTestApp(at: targetAppB, version: "0.5.1", bundleIdentifier: "dev.himalaya.macos", workDir: tempRoot)
        let scriptTextB = GitHubReleaseUpdater.buildSwapScript(
            pid: try exitedChildPID(),
            targetAppURL: targetAppB,
            stagedAppURL: missingStagedB,
            workDirURL: nil,
            relaunch: false,
            logFileURL: logB,
            errorMarkerURL: errB,
            scriptSelfURL: scriptB
        )
        try AtomicFileStore.writeAtomically(Data(scriptTextB.utf8), to: scriptB, permissions: 0o700)
        let runB = await AsyncProcessRunner.run(
            executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: [scriptB.path],
            timeout: .seconds(15)
        )
        #expect(runB.exitCode == 1)
        #expect(try String(contentsOf: targetAppB.appendingPathComponent("Contents/Resources/version.txt"), encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines) == "0.5.1")
        let (verifyRCB, _, _) = try runProcess(
            URL(fileURLWithPath: "/usr/bin/codesign"),
            args: ["--verify", "--deep", "--strict", targetAppB.path],
            env: [:]
        )
        #expect(verifyRCB == 0)
        let errContentB = try String(contentsOf: errB, encoding: .utf8)
        #expect(errContentB.contains("Staged app bundle is missing or invalid before swap"))

        // Scenarios C & D rely on POSIX directory mode 0555 blocking unlink/rename for non-root users
        if Darwin.geteuid() != 0 {
            // Scenario C: Mid-swap rollback when mv "$STAGED" "$APP" fails AFTER mv "$APP" "$BACKUP"
            let dirC = tempRoot.appendingPathComponent("scenario-c", isDirectory: true)
            let targetAppC = dirC.appendingPathComponent("Himalaya.app", isDirectory: true)
            let lockedStagedParent = dirC.appendingPathComponent("locked-staging", isDirectory: true)
            let stagedAppC = lockedStagedParent.appendingPathComponent("Himalaya.app", isDirectory: true)
            let logC = dirC.appendingPathComponent("last-swap.log")
            let errC = dirC.appendingPathComponent("last-swap-error.txt")
            let scriptC = dirC.appendingPathComponent("swap-c.sh")

            try createSignedUpdaterTestApp(at: targetAppC, version: "0.5.1", bundleIdentifier: "dev.himalaya.macos", workDir: tempRoot)
            try createSignedUpdaterTestApp(at: stagedAppC, version: "0.5.2", bundleIdentifier: "dev.himalaya.macos", workDir: tempRoot)

            dirsToUnlock.append(lockedStagedParent)
            #expect(Darwin.chmod(lockedStagedParent.path, 0o555) == 0)

            let scriptTextC = GitHubReleaseUpdater.buildSwapScript(
                pid: try exitedChildPID(),
                targetAppURL: targetAppC,
                stagedAppURL: stagedAppC,
                workDirURL: nil,
                relaunch: false,
                logFileURL: logC,
                errorMarkerURL: errC,
                scriptSelfURL: scriptC
            )
            try AtomicFileStore.writeAtomically(Data(scriptTextC.utf8), to: scriptC, permissions: 0o700)
            let runC = await AsyncProcessRunner.run(
                executable: URL(fileURLWithPath: "/bin/sh"),
                arguments: [scriptC.path],
                timeout: .seconds(15)
            )
            #expect(runC.exitCode == 1)
            #expect(try String(contentsOf: targetAppC.appendingPathComponent("Contents/Resources/version.txt"), encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines) == "0.5.1")
            #expect(!fm.fileExists(atPath: targetAppC.path + ".himalaya-backup"))
            let (verifyRCC, _, _) = try runProcess(
                URL(fileURLWithPath: "/usr/bin/codesign"),
                args: ["--verify", "--deep", "--strict", targetAppC.path],
                env: [:]
            )
            #expect(verifyRCC == 0)
            let errContentC = try String(contentsOf: errC, encoding: .utf8)
            #expect(errContentC.contains("restored previous version"))

            // Scenario D: Residual unremovable $BACKUP aborts BEFORE mv "$APP" "$BACKUP" (zero directory nesting corruption)
            let dirD = tempRoot.appendingPathComponent("scenario-d", isDirectory: true)
            let targetAppD = dirD.appendingPathComponent("Himalaya.app", isDirectory: true)
            let stagedAppD = dirD.appendingPathComponent("staged/Himalaya.app", isDirectory: true)
            let residualBackupD = URL(fileURLWithPath: targetAppD.path + ".himalaya-backup", isDirectory: true)
            let logD = dirD.appendingPathComponent("last-swap.log")
            let errD = dirD.appendingPathComponent("last-swap-error.txt")
            let scriptD = dirD.appendingPathComponent("swap-d.sh")

            try createSignedUpdaterTestApp(at: targetAppD, version: "0.5.1", bundleIdentifier: "dev.himalaya.macos", workDir: tempRoot)
            try createSignedUpdaterTestApp(at: stagedAppD, version: "0.5.2", bundleIdentifier: "dev.himalaya.macos", workDir: tempRoot)
            try fm.createDirectory(at: residualBackupD, withIntermediateDirectories: true)
            try Data("locked".utf8).write(to: residualBackupD.appendingPathComponent("sentinel.txt"))

            dirsToUnlock.append(residualBackupD)
            #expect(Darwin.chmod(residualBackupD.path, 0o555) == 0)

            let scriptTextD = GitHubReleaseUpdater.buildSwapScript(
                pid: try exitedChildPID(),
                targetAppURL: targetAppD,
                stagedAppURL: stagedAppD,
                workDirURL: nil,
                relaunch: false,
                logFileURL: logD,
                errorMarkerURL: errD,
                scriptSelfURL: scriptD
            )
            try AtomicFileStore.writeAtomically(Data(scriptTextD.utf8), to: scriptD, permissions: 0o700)
            let runD = await AsyncProcessRunner.run(
                executable: URL(fileURLWithPath: "/bin/sh"),
                arguments: [scriptD.path],
                timeout: .seconds(15)
            )
            #expect(runD.exitCode == 1)
            let errContentD = try String(contentsOf: errD, encoding: .utf8)
            #expect(errContentD.contains("Failed clearing existing backup path before swap"))
            // Original app stays completely intact at targetAppD and was NOT nested inside residualBackupD/Himalaya.app
            #expect(try String(contentsOf: targetAppD.appendingPathComponent("Contents/Resources/version.txt"), encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines) == "0.5.1")
            #expect(!fm.fileExists(atPath: residualBackupD.appendingPathComponent("Himalaya.app").path))
            let (verifyRCD, _, _) = try runProcess(
                URL(fileURLWithPath: "/usr/bin/codesign"),
                args: ["--verify", "--deep", "--strict", targetAppD.path],
                env: [:]
            )
            #expect(verifyRCD == 0)
        }
    }

    @Test("E2E 14: Process boundary strips libhimalaya_proxy.dylib for out-of-bundle binaries, arm64e system tools, and in-bundle scripts while preserving in-bundle Mach-O children")
    func e2eProcessBoundaryDyldIsolation() throws {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("himalaya-e2e-boundary-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempRoot) }

        let server = try E2ESocks5MockServer()
        defer { server.stop() }
        let expectedAllProxy = "socks5h://127.0.0.1:\(server.port)"

        // Build isolated MockTarget.app via RuntimeBuilder
        let mockSourceApp = try createMockTargetApp(in: tempRoot, withNestedHelper: false)
        let paths = AppSupportPaths(rootURL: tempRoot.appendingPathComponent("support", isDirectory: true))
        let payloads = RuntimePayloads(
            interposeDylibURL: cArtifact("libhimalaya_proxy.dylib"),
            gateLauncherURL: cArtifact("HimalayaGateLauncher")
        )
        let builder = RuntimeBuilder(paths: paths)
        let runtimeApp = try builder.buildIsolatedCopy(
            sourceAppURL: mockSourceApp,
            payloads: payloads,
            targetAppName: "MockTarget.app",
            onStage: { _ in }
        )

        let cfg = ProxyConfig(
            host: "127.0.0.1",
            mixedPort: server.port,
            socksPort: server.port,
            httpPort: 0,
            httpsPort: 0,
            preLaunchGateEnabled: true,
            blockUDP: true
        )
        let plan = try IsolatedCopyEngine().prepareLaunchPlan(
            sourceAppURL: mockSourceApp,
            runtimeAppURL: runtimeApp,
            config: cfg,
            paths: paths
        )

        struct DyldDumpPayload: Decodable {
            let DYLD_INSERT_LIBRARIES: String
            let ALL_PROXY: String
        }

        func decodeDyldDump(_ stdout: String) throws -> DyldDumpPayload {
            let trimmed = stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            return try JSONDecoder().decode(DyldDumpPayload.self, from: Data(trimmed.utf8))
        }

        // 1. In-bundle Mach-O child MUST preserve libhimalaya_proxy.dylib injection
        let innerHelper = runtimeApp.appendingPathComponent("Contents/Resources/inner_helper")
        try fm.copyItem(at: cArtifact("himalaya_test_target"), to: innerHelper)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: innerHelper.path)
        let (innerSignRC, _, innerSignErr) = try runProcess(
            URL(fileURLWithPath: "/usr/bin/codesign"),
            args: ["--force", "--sign", "-", innerHelper.path],
            env: [:]
        )
        #expect(innerSignRC == 0, "Failed ad-hoc signing inner_helper: \(innerSignErr)")

        for mode in ["posix_spawn", "execve"] {
            let (rc, out, err) = try runProcess(
                plan.executableURL,
                args: ["spawn-env", mode, innerHelper.path, "dump-dyld"],
                env: plan.environment
            )
            #expect(rc == 0, "In-bundle \(mode) failed (rc=\(rc)): \(err)")
            let dump = try decodeDyldDump(out)
            #expect(dump.DYLD_INSERT_LIBRARIES.contains("libhimalaya_proxy.dylib"), "Expected dylib preserved for in-bundle \(mode), got: \(dump.DYLD_INSERT_LIBRARIES)")
            #expect(dump.ALL_PROXY == expectedAllProxy)
        }

        // 2. Out-of-bundle Mach-O child MUST strip libhimalaya_proxy.dylib across all spawn/exec paths while preserving ALL_PROXY
        let externalBinDir = tempRoot.appendingPathComponent("external-bin", isDirectory: true)
        try fm.createDirectory(at: externalBinDir, withIntermediateDirectories: true)
        let externalTool = externalBinDir.appendingPathComponent("external_tool")
        try fm.copyItem(at: cArtifact("himalaya_test_target"), to: externalTool)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: externalTool.path)
        let (extSignRC, _, extSignErr) = try runProcess(
            URL(fileURLWithPath: "/usr/bin/codesign"),
            args: ["--force", "--sign", "-", externalTool.path],
            env: [:]
        )
        #expect(extSignRC == 0, "Failed ad-hoc signing external_tool: \(extSignErr)")

        var envWithExternalPath = plan.environment
        let basePath = ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin"
        envWithExternalPath["PATH"] = "\(externalBinDir.path):\(basePath)"

        let externalCases: [(mode: String, target: String)] = [
            ("posix_spawn", externalTool.path),
            ("posix_spawnp", "external_tool"),
            ("execve", externalTool.path),
            ("execv", externalTool.path),
            ("execvp", "external_tool"),
            ("execvP", "external_tool")
        ]
        for testCase in externalCases {
            let (rc, out, err) = try runProcess(
                plan.executableURL,
                args: ["spawn-env", testCase.mode, testCase.target, "dump-dyld"],
                env: envWithExternalPath
            )
            #expect(rc == 0, "Out-of-bundle \(testCase.mode) failed (rc=\(rc)): \(err)")
            let dump = try decodeDyldDump(out)
            #expect(dump.DYLD_INSERT_LIBRARIES == "UNSET", "Expected DYLD_INSERT_LIBRARIES stripped for \(testCase.mode), got: \(dump.DYLD_INSERT_LIBRARIES)")
            #expect(dump.ALL_PROXY == expectedAllProxy, "Expected ALL_PROXY preserved for \(testCase.mode), got: \(dump.ALL_PROXY)")
        }

        // 2b. Symlink inside bundle pointing outside bundle MUST resolve via F_GETPATH and strip injection
        let escapeLink = runtimeApp.appendingPathComponent("Contents/Resources/escape_external_link")
        try fm.createSymbolicLink(at: escapeLink, withDestinationURL: externalTool)
        for mode in ["posix_spawn", "execve"] {
            let (rc, out, err) = try runProcess(
                plan.executableURL,
                args: ["spawn-env", mode, escapeLink.path, "dump-dyld"],
                env: plan.environment
            )
            #expect(rc == 0, "Symlink-escape \(mode) failed (rc=\(rc)): \(err)")
            let dump = try decodeDyldDump(out)
            #expect(dump.DYLD_INSERT_LIBRARIES == "UNSET", "Symlink pointing outside bundle must strip dylib (\(mode)), got: \(dump.DYLD_INSERT_LIBRARIES)")
            #expect(dump.ALL_PROXY == expectedAllProxy)
        }

        // 2c. Partial stripping: remove ONLY libhimalaya_proxy.dylib while preserving another user dylib
        let dummySrc = tempRoot.appendingPathComponent("other_dummy.c")
        let dummyDylib = tempRoot.appendingPathComponent("libother_dummy.dylib")
        try Data("void himalaya_e2e_other_dummy(void) {}\n".utf8).write(to: dummySrc)
        let (ccDummyRC, _, ccDummyErr) = try runProcess(
            URL(fileURLWithPath: "/usr/bin/clang"),
            args: ["-dynamiclib", "-O0", dummySrc.path, "-o", dummyDylib.path],
            env: [:]
        )
        #expect(ccDummyRC == 0, "Failed building harmless dummy dylib: \(ccDummyErr)")
        let (signDummyRC, _, signDummyErr) = try runProcess(
            URL(fileURLWithPath: "/usr/bin/codesign"),
            args: ["--force", "--sign", "-", dummyDylib.path],
            env: [:]
        )
        #expect(signDummyRC == 0, "Failed signing harmless dummy dylib: \(signDummyErr)")

        var envWithOtherDylib = plan.environment
        envWithOtherDylib["DYLD_INSERT_LIBRARIES"] = dummyDylib.path
        for mode in ["posix_spawn", "execve"] {
            let (rc, out, err) = try runProcess(
                plan.executableURL,
                args: ["spawn-env", mode, externalTool.path, "dump-dyld"],
                env: envWithOtherDylib
            )
            #expect(rc == 0, "Partial-strip \(mode) failed (rc=\(rc)): \(err)")
            let dump = try decodeDyldDump(out)
            #expect(dump.DYLD_INSERT_LIBRARIES == dummyDylib.path, "Expected only libother_dummy.dylib preserved (\(mode)), got: \(dump.DYLD_INSERT_LIBRARIES)")
            #expect(!dump.DYLD_INSERT_LIBRARIES.contains("libhimalaya_proxy.dylib"))
            #expect(dump.ALL_PROXY == expectedAllProxy)
        }

        // 2d. Explicit envp == NULL MUST pass empty environment and NEVER leak parent's environ (DYLD_INSERT_LIBRARIES & ALL_PROXY both UNSET)
        let nullEnvCases: [(mode: String, target: String)] = [
            ("posix_spawn_null_env", externalTool.path),
            ("posix_spawnp_null_env", "external_tool"),
            ("execve_null_env", externalTool.path)
        ]
        for testCase in nullEnvCases {
            let (rc, out, err) = try runProcess(
                plan.executableURL,
                args: ["spawn-env", testCase.mode, testCase.target, "dump-dyld"],
                env: envWithExternalPath
            )
            #expect(rc == 0, "Null-env \(testCase.mode) failed (rc=\(rc)): \(err)")
            let dump = try decodeDyldDump(out)
            #expect(dump.DYLD_INSERT_LIBRARIES == "UNSET", "Expected DYLD_INSERT_LIBRARIES UNSET for \(testCase.mode), got: \(dump.DYLD_INSERT_LIBRARIES)")
            #expect(dump.ALL_PROXY == "UNSET", "Expected ALL_PROXY UNSET (no parent env leak) for \(testCase.mode), got: \(dump.ALL_PROXY)")
        }

        // 3. System arm64e binaries (/bin/sh, /bin/cat) and in-bundle #!/bin/sh script MUST exit 0 (never 134) with UNSET
        for (mode, shTarget) in [("posix_spawn", "/bin/sh"), ("posix_spawnp", "sh"), ("execve", "/bin/sh"), ("execvp", "sh")] {
            let (rc, out, err) = try runProcess(
                plan.executableURL,
                args: ["spawn-env", mode, shTarget, "-c", "printf '%s' \"${DYLD_INSERT_LIBRARIES:-UNSET}\""],
                env: plan.environment
            )
            #expect(rc == 0, "/bin/sh via \(mode) exited \(rc) (err=\(err))")
            #expect(out == "UNSET", "/bin/sh via \(mode) saw unexpected DYLD_INSERT_LIBRARIES: \(out)")
        }

        let sampleFile = tempRoot.appendingPathComponent("cat-sample.txt")
        try Data("himalaya-arm64e-cat-ok\n".utf8).write(to: sampleFile)
        for (mode, catTarget) in [("posix_spawn", "/bin/cat"), ("execvp", "cat")] {
            let (rc, out, err) = try runProcess(
                plan.executableURL,
                args: ["spawn-env", mode, catTarget, sampleFile.path],
                env: plan.environment
            )
            #expect(rc == 0, "/bin/cat via \(mode) exited \(rc) (err=\(err))")
            #expect(out == "himalaya-arm64e-cat-ok\n")
        }

        let hookScript = runtimeApp.appendingPathComponent("Contents/Resources/precommit-hook.sh")
        let hookBody = """
        #!/bin/sh
        printf "HOOK_OK:%s" "${DYLD_INSERT_LIBRARIES:-UNSET}"
        """
        try Data((hookBody + "\n").utf8).write(to: hookScript)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hookScript.path)

        for mode in ["posix_spawn", "execve"] {
            let (rc, out, err) = try runProcess(
                plan.executableURL,
                args: ["spawn-env", mode, hookScript.path],
                env: plan.environment
            )
            #expect(rc == 0, "In-bundle #!/bin/sh script via \(mode) exited \(rc) (err=\(err))")
            #expect(out == "HOOK_OK:UNSET", "In-bundle script via \(mode) leaked DYLD_INSERT_LIBRARIES: \(out)")
        }
    }

    @Test("E2E: Non-blocking AF_UNIX injection telemetry captures DNS/TCP/UDP/Exec/Error, enforces token auth, strips out-of-bundle credentials & stays Fail-Open")
    func testInjectionTelemetryEndToEnd() throws {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("HimalayaE2E-Telem-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempRoot) }

        let paths = AppSupportPaths(rootURL: tempRoot.appendingPathComponent("AppSupport", isDirectory: true))
        try paths.ensureBaseDirectories()

        let sockURL = paths.interposeTelemetrySocketURL
        #expect(sockURL.path.utf8.count <= 103, "Socket path must fit Darwin sun_path (103 bytes): \(sockURL.path)")
        let token = try InterposeTelemetryTokenStore.loadOrCreate(at: paths.telemetryTokenURL)
        #expect(token != 0)

        let receiver = InterposeTelemetryReceiver(
            socketURL: sockURL,
            tokenURL: paths.telemetryTokenURL,
            capacity: 500
        )
        receiver.start()
        defer { receiver.stop() }

        // Wait briefly for async bind on serial queue
        var bound = false
        for _ in 0..<50 {
            if receiver.currentSnapshotSync().receiverState == .listening {
                bound = true
                break
            }
            Thread.sleep(forTimeInterval: 0.01)
        }
        #expect(bound, "InterposeTelemetryReceiver failed to enter .listening state")

        // Build isolated MockTarget.app + mock SOCKS5 proxy
        let mockSourceApp = try createMockTargetApp(in: tempRoot, withNestedHelper: false)
        let payloads = RuntimePayloads(
            interposeDylibURL: cArtifact("libhimalaya_proxy.dylib"),
            gateLauncherURL: cArtifact("HimalayaGateLauncher")
        )
        let builder = RuntimeBuilder(paths: paths)
        let runtimeApp = try builder.buildIsolatedCopy(
            sourceAppURL: mockSourceApp,
            payloads: payloads,
            targetAppName: "MockTarget.app",
            onStage: { _ in }
        )

        let socks = try E2ESocks5MockServer()
        defer { socks.stop() }

        let cfg = ProxyConfig(
            host: "127.0.0.1",
            mixedPort: socks.port,
            socksPort: socks.port,
            httpPort: 0,
            httpsPort: 0,
            noProxy: "localhost,127.0.0.1",
            preLaunchGateEnabled: true,
            blockUDP: true
        )
        let plan = try IsolatedCopyEngine().prepareLaunchPlan(
            sourceAppURL: mockSourceApp,
            runtimeAppURL: runtimeApp,
            config: cfg,
            paths: paths
        )

        // 1. Trigger getaddrinfo (FakeIP) + connect (SOCKS5 TCP)
        let (rc1, _, err1) = try runProcess(
            plan.executableURL,
            args: ["--resolve-tcp", "telemetry-check.example.test", "443"],
            env: plan.environment
        )
        #expect(rc1 == 0, "--resolve-tcp failed: \(err1)")

        // 2. Trigger UDP/443 (QUIC) block (himalaya_test_target exits 42 on EACCES block)
        let (rc2, _, _) = try runProcess(
            plan.executableURL,
            args: ["--udp", "1.1.1.1", "443"],
            env: plan.environment
        )
        #expect(rc2 == 42, "--udp expected blocked EACCES (exit 42), got \(rc2)")

        // 2b. Trigger connectx TCP + UDP/53 LAN DNS block + IPv6 AAAA block + in-bundle EXEC_PRESERVED
        let (rc2b, _, err2b) = try runProcess(
            plan.executableURL,
            args: ["--connectx", "93.184.216.34", "443"],
            env: plan.environment
        )
        #expect(rc2b == 0, "--connectx failed: \(err2b)")

        let (rc2c, _, _) = try runProcess(
            plan.executableURL,
            args: ["--udp-lan-dns", "10.0.0.1", "53"],
            env: plan.environment
        )
        #expect(rc2c == 42, "--udp-lan-dns expected blocked EACCES (exit 42), got \(rc2c)")

        let (rc2d, _, _) = try runProcess(
            plan.executableURL,
            args: ["--check-gai", "aaaa-block.example.test", "443"],
            env: plan.environment
        )
        #expect(rc2d == 0, "--check-gai failed")

        let innerHelper = runtimeApp.appendingPathComponent("Contents/Resources/telem_inner_helper")
        try fm.copyItem(at: cArtifact("himalaya_test_target"), to: innerHelper)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: innerHelper.path)
        let (signInnerRC, _, _) = try runProcess(
            URL(fileURLWithPath: "/usr/bin/codesign"),
            args: ["--force", "--sign", "-", innerHelper.path],
            env: [:]
        )
        #expect(signInnerRC == 0)
        let (rc2e, _, err2e) = try runProcess(
            plan.executableURL,
            args: ["spawn-env", "posix_spawn", innerHelper.path, "dump-dyld"],
            env: plan.environment
        )
        #expect(rc2e == 0, "in-bundle posix_spawn failed: \(err2e)")

        // 3. Trigger out-of-bundle posix_spawn (/bin/sh) -> verify BOTH EXEC_STRIPPED telemetry AND stripped credentials in child env
        let (rc3, out3, err3) = try runProcess(
            plan.executableURL,
            args: [
                "spawn-env", "posix_spawn", "/bin/sh", "-c",
                "printf '%s|%s|%s' \"${DYLD_INSERT_LIBRARIES:-UNSET}\" \"${HIMALAYA_TELEMETRY_SOCK:-UNSET}\" \"${HIMALAYA_TELEMETRY_TOKEN:-UNSET}\""
            ],
            env: plan.environment
        )
        #expect(rc3 == 0, "posix_spawn /bin/sh failed: \(err3)")
        #expect(out3 == "UNSET|UNSET|UNSET", "Out-of-bundle child MUST NOT inherit DYLD or telemetry credentials, got: \(out3)")

        // 4. Send a spoofed datagram with wrong token -> receiver MUST reject it
        let spoofed = InjectionTelemetryPacketCodec.encode(
            InjectionTelemetryEvent(
                id: 0,
                timestamp: Date(),
                kind: .tcpError,
                phase: .socks5Handshake,
                pid: 99999,
                errNo: ECONNREFUSED,
                port: 443,
                processName: "spoof",
                target: "spoofed.invalid"
            ),
            token: token ^ 0xDEAD_BEEF
        )
        let spoofFD = socket(AF_UNIX, SOCK_DGRAM, 0)
        #expect(spoofFD >= 0)
        if spoofFD >= 0 {
            var sun = sockaddr_un()
            sun.sun_family = sa_family_t(AF_UNIX)
            sun.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
            let pathBytes = Array(sockURL.path.utf8)
            withUnsafeMutableBytes(of: &sun.sun_path) { raw in
                raw.initializeMemory(as: UInt8.self, repeating: 0)
                for (idx, b) in pathBytes.enumerated() { raw[idx] = b }
            }
            spoofed.withUnsafeBytes { buf in
                withUnsafePointer(to: &sun) { saPtr in
                    saPtr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                        _ = sendto(spoofFD, buf.baseAddress, buf.count, 0, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
                    }
                }
            }
            _ = close(spoofFD)
        }

        // 5. Trigger TCP error against closed SOCKS5 port (gate disabled so connect runs directly)
        let tempClosed = try E2ESocks5MockServer()
        let closedPort = tempClosed.port
        tempClosed.stop()
        let brokenCfg = ProxyConfig(
            host: "127.0.0.1",
            mixedPort: closedPort,
            socksPort: closedPort,
            httpPort: 0,
            httpsPort: 0,
            noProxy: "localhost,127.0.0.1",
            preLaunchGateEnabled: false,
            blockUDP: true
        )
        let brokenPlan = try IsolatedCopyEngine().prepareLaunchPlan(
            sourceAppURL: mockSourceApp,
            runtimeAppURL: runtimeApp,
            config: brokenCfg,
            paths: paths
        )
        let (rc4, _, _) = try runProcess(
            brokenPlan.executableURL,
            args: ["--tcp", "93.184.216.34", "443"],
            env: brokenPlan.environment
        )
        #expect(rc4 != 0, "Expected --tcp against closed proxy port to fail")

        // Poll snapshot briefly for all real event categories
        var snapshot = receiver.currentSnapshotSync()
        for _ in 0..<50 {
            snapshot = receiver.currentSnapshotSync()
            let kinds = Set(snapshot.entries.map(\.kind))
            if kinds.contains(.dnsFakeIP)
                && kinds.contains(.dnsBlockedV6)
                && kinds.contains(.tcpProxy)
                && kinds.contains(.udpBlocked)
                && kinds.contains(.execPreserved)
                && kinds.contains(.execStripped)
                && kinds.contains(.tcpError) {
                break
            }
            Thread.sleep(forTimeInterval: 0.02)
        }

        let entries = snapshot.entries
        let hasDNS = entries.contains { $0.kind == .dnsFakeIP && $0.target == "telemetry-check.example.test" && $0.hasFakeIP }
        let hasV6Block = entries.contains { $0.kind == .dnsBlockedV6 && $0.target == "aaaa-block.example.test" }
        let hasTCP = entries.contains { $0.kind == .tcpProxy && $0.target == "telemetry-check.example.test" && $0.port == 443 }
        let hasConnectX = entries.contains { $0.kind == .tcpProxy && $0.isConnectX && $0.port == 443 }
        let hasUDPQuic = entries.contains { $0.kind == .udpBlocked && $0.phase == .udpQuic && $0.port == 443 }
        let hasUDPDns53 = entries.contains { $0.kind == .udpBlocked && $0.phase == .udpDns53 && $0.port == 53 }
        let hasPreserved = entries.contains { $0.kind == .execPreserved && $0.target == "telem_inner_helper" }
        let hasStrip = entries.contains { $0.kind == .execStripped && $0.target == "sh" }
        let hasTCPErr = entries.contains { $0.kind == .tcpError && $0.phase == .proxyTcpConnect && $0.errNo == ECONNREFUSED }
        let hasSpoof = entries.contains { $0.target == "spoofed.invalid" }
        #expect(hasDNS, "Expected DNS_FAKEIP telemetry event")
        #expect(hasV6Block, "Expected DNS_BLOCKED_V6 telemetry event")
        #expect(hasTCP, "Expected TCP_PROXY telemetry event")
        #expect(hasConnectX, "Expected connectx TCP_PROXY telemetry event")
        #expect(hasUDPQuic, "Expected UDP_BLOCKED (QUIC) telemetry event")
        #expect(hasUDPDns53, "Expected UDP_BLOCKED (DNS53) telemetry event")
        #expect(hasPreserved, "Expected EXEC_PRESERVED telemetry event")
        #expect(hasStrip, "Expected EXEC_STRIPPED telemetry event")
        #expect(hasTCPErr, "Expected TCP_ERROR (ECONNREFUSED) telemetry event")
        #expect(!hasSpoof, "Spoofed token packet MUST be dropped")

        // 6. Fail-Open check: after stopping receiver (socket unlinked), MockTarget still proxies TCP cleanly
        receiver.stop()
        for _ in 0..<50 where receiver.currentSnapshotSync().receiverState != .stopped {
            Thread.sleep(forTimeInterval: 0.01)
        }
        let okPlan = try IsolatedCopyEngine().prepareLaunchPlan(
            sourceAppURL: mockSourceApp,
            runtimeAppURL: runtimeApp,
            config: cfg,
            paths: paths
        )
        let (rc5, _, err5) = try runProcess(
            okPlan.executableURL,
            args: ["--resolve-tcp", "fail-open-after-stop.example.test", "443"],
            env: okPlan.environment
        )
        #expect(rc5 == 0, "Proxy routing MUST remain Fail-Open when telemetry receiver is stopped: \(err5)")
    }

    @Test("E2E Clean Build, freshness diagnostics, interactive uninstall, force uninstall & host safety isolation")
    func testCleanBuildAndUninstallLifecycle() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("himalaya-e2e-clean-uninst-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let mockSourceApp = try createMockTargetApp(in: tempRoot, withNestedHelper: true)
        let paths = AppSupportPaths(rootURL: tempRoot.appendingPathComponent("support", isDirectory: true))
        try paths.ensureBaseDirectories()

        // Seed protected Himalaya user files that MUST NEVER be deleted by Clean Build or Force Uninstall
        let protectedConfig = Data("{\"host\":\"127.0.0.1\"}".utf8)
        let protectedPrefs = Data("{\"appearance\":\"dark\"}".utf8)
        let protectedSingBox = Data("{\"inbounds\":[]}".utf8)
        let protectedLog = Data("himalaya-main-log\n".utf8)
        try protectedConfig.write(to: paths.configURL)
        try protectedPrefs.write(to: paths.preferencesURL)
        try protectedSingBox.write(to: paths.singBoxConfigURL)
        try protectedLog.write(to: paths.appLogURL)

        let payloads = RuntimePayloads(
            interposeDylibURL: cArtifact("libhimalaya_proxy.dylib"),
            gateLauncherURL: cArtifact("HimalayaGateLauncher")
        )

        actor MockProcessController: RuntimeProcessController {
            private var alivePIDs: Set<Int32>
            private var ignoreGraceful: Bool
            private var gracefulCalls: [Int32] = []
            private var forceKillCalls: [Int32] = []

            init(pids: [Int32], ignoreGraceful: Bool) {
                self.alivePIDs = Set(pids)
                self.ignoreGraceful = ignoreGraceful
            }

            func reset(pids: [Int32], ignoreGraceful: Bool) {
                self.alivePIDs = Set(pids)
                self.ignoreGraceful = ignoreGraceful
                self.gracefulCalls = []
                self.forceKillCalls = []
            }

            func snapshotCalls() -> (graceful: [Int32], forceKill: [Int32]) {
                (gracefulCalls, forceKillCalls)
            }

            func runningIsolatedProcesses(for runtimeAppURL: URL, protectedSourcePaths: [String]) async -> [RuntimeProcessHandle] {
                alivePIDs.sorted().map {
                    RuntimeProcessHandle(pid: $0, bundlePath: runtimeAppURL.standardizedFileURL.path, localizedName: "MockTarget")
                }
            }

            func terminateGracefully(handle: RuntimeProcessHandle) async -> Bool {
                gracefulCalls.append(handle.pid)
                if !ignoreGraceful {
                    alivePIDs.remove(handle.pid)
                }
                return true
            }

            func forceKill(handle: RuntimeProcessHandle) async -> Bool {
                forceKillCalls.append(handle.pid)
                alivePIDs.remove(handle.pid)
                return true
            }

            func isProcessAlive(handle: RuntimeProcessHandle) async -> Bool {
                alivePIDs.contains(handle.pid)
            }
        }

        final class StageRecorder<S: Sendable>: @unchecked Sendable {
            private let lock = NSLock()
            private var items: [S] = []
            func append(_ s: S) {
                lock.lock()
                items.append(s)
                lock.unlock()
            }
            func all() -> [S] {
                lock.lock()
                defer { lock.unlock() }
                return items
            }
        }

        let builder = RuntimeBuilder(paths: paths)
        let mockProc = MockProcessController(pids: [], ignoreGraceful: false)

        // 1. Standard Build -> up-to-date diagnosis
        let standardStages = StageRecorder<RuntimeBuildStage>()
        let runtimeApp = try await builder.buildIsolatedCopyAsync(
            sourceAppURL: mockSourceApp,
            payloads: payloads,
            targetAppName: "MockTarget.app",
            mode: .standard,
            processController: mockProc,
            onStage: { standardStages.append($0) }
        )
        #expect(standardStages.all() == RuntimeBuildStage.standardStages)
        let freshDiag = await builder.diagnoseRuntimeFreshness(
            sourceAppURL: mockSourceApp,
            runtimeAppURL: runtimeApp,
            payloads: payloads
        )
        #expect(freshDiag.reason == .upToDate)
        #expect((freshDiag.bundleSizeBytes ?? 0) > 0)

        // 2. Freshness diagnostics: corrupt manifest & invalid signature detection
        let manifestURL = runtimeApp.appendingPathComponent("Contents/Resources/\(RuntimeBuilder.runtimeManifestFileName)")
        try Data("{broken".utf8).write(to: manifestURL)
        let corruptDiag = await builder.diagnoseRuntimeFreshness(
            sourceAppURL: mockSourceApp,
            runtimeAppURL: runtimeApp,
            payloads: payloads
        )
        #expect(corruptDiag.reason == .manifestMissingOrCorrupt)

        // 3. Seed stale staging folder + transient runtime state files + running isolated mock PID -> Clean Build
        let staleStaging = paths.runtimeDirectoryURL.appendingPathComponent(".staging-stale-e2e", isDirectory: true)
        try FileManager.default.createDirectory(at: staleStaging, withIntermediateDirectories: true)
        try Data("stale".utf8).write(to: staleStaging.appendingPathComponent("junk.txt"))
        try Data("HIMALAYA_PROXY_PORT=2081\n".utf8).write(to: paths.proxyEnvURL)
        try Data("0123456789abcdef\n".utf8).write(to: paths.telemetryTokenURL)
        let gateErrURL = paths.logsDirectoryURL.appendingPathComponent("gate-last-error.json")
        try Data("{\"reason\":\"unreachable\"}".utf8).write(to: gateErrURL)

        await mockProc.reset(pids: [42001], ignoreGraceful: false)
        let cleanStages = StageRecorder<RuntimeBuildStage>()
        let rebuiltApp = try await builder.buildIsolatedCopyAsync(
            sourceAppURL: mockSourceApp,
            payloads: payloads,
            targetAppName: "MockTarget.app",
            mode: .clean,
            processController: mockProc,
            onStage: { cleanStages.append($0) }
        )
        #expect(cleanStages.all() == RuntimeBuildStage.cleanStages)
        #expect(await mockProc.snapshotCalls().graceful == [42001])
        #expect(!FileManager.default.fileExists(atPath: staleStaging.path))
        #expect(!FileManager.default.fileExists(atPath: paths.proxyEnvURL.path))
        #expect(!FileManager.default.fileExists(atPath: paths.telemetryTokenURL.path))
        #expect(!FileManager.default.fileExists(atPath: gateErrURL.path))
        #expect(await builder.verifySignatureAsync(at: rebuiltApp))
        #expect(await builder.diagnoseRuntimeFreshness(sourceAppURL: mockSourceApp, runtimeAppURL: rebuiltApp, payloads: payloads).reason == .upToDate)

        // 4. Interactive Standard Uninstall: stubborn process MUST reject gracefully (never SIGKILL)
        let service = RuntimeMaintenanceService(
            paths: paths,
            processController: mockProc,
            gracefulTimeoutMs: 120,
            forceGracefulTimeoutMs: 80,
            forceKillTimeoutMs: 120
        )
        try Data("HIMALAYA_PROXY_PORT=2081\n".utf8).write(to: paths.proxyEnvURL)
        await mockProc.reset(pids: [42002], ignoreGraceful: true)

        var caughtStubborn = false
        do {
            _ = try await service.executeUninstall(
                appName: "MockTarget.app",
                mode: .standard,
                selection: .standardDefault,
                protectedSourcePaths: [mockSourceApp.path]
            )
        } catch RuntimeMaintenanceError.processesStillRunning(let pids) {
            caughtStubborn = (pids == [42002])
        }
        #expect(caughtStubborn, "Standard uninstall must fail gracefully without SIGKILL on stubborn processes")
        #expect(await mockProc.snapshotCalls().forceKill.isEmpty)
        #expect(FileManager.default.fileExists(atPath: rebuiltApp.path))

        // 5. Force Uninstall: escalates SIGKILL, repairs read-only permissions, purges bundle + state, preserves protected files
        let lockedFile = rebuiltApp.appendingPathComponent("Contents/Resources/readonly-lock.txt")
        try Data("locked".utf8).write(to: lockedFile)
        _ = chmod(lockedFile.path, 0o400)

        let forceStages = StageRecorder<RuntimeUninstallStage>()
        let forceReport = try await service.executeUninstall(
            appName: "MockTarget.app",
            mode: .force,
            selection: .standardDefault,
            protectedSourcePaths: [mockSourceApp.path],
            onStage: { forceStages.append($0) }
        )
        #expect(forceStages.all() == RuntimeUninstallStage.allCases)
        #expect(forceReport.forceKilledPIDs == [42002])
        #expect(forceReport.isCleanAfterwards)
        #expect(!FileManager.default.fileExists(atPath: rebuiltApp.path))
        #expect(!FileManager.default.fileExists(atPath: paths.proxyEnvURL.path))

        // Protected source app & Himalaya configs/logs MUST survive 100% intact
        #expect(FileManager.default.fileExists(atPath: mockSourceApp.path))
        #expect((try? Data(contentsOf: paths.configURL)) == protectedConfig)
        #expect((try? Data(contentsOf: paths.preferencesURL)) == protectedPrefs)
        #expect((try? Data(contentsOf: paths.singBoxConfigURL)) == protectedSingBox)
        #expect((try? Data(contentsOf: paths.appLogURL)) == protectedLog)

        // 6. Symlink escape guard: planting a symlink at runtimeApp pointing to mockSourceApp MUST NEVER touch mockSourceApp
        try FileManager.default.createSymbolicLink(at: rebuiltApp, withDestinationURL: mockSourceApp)
        var symlinkRejected = false
        do {
            _ = try await service.executeUninstall(
                appName: "MockTarget.app",
                mode: .standard,
                selection: .standardDefault,
                protectedSourcePaths: [mockSourceApp.path]
            )
        } catch RuntimeMaintenanceError.symlinkEscapeDetected {
            symlinkRejected = true
        }
        #expect(symlinkRejected, "Standard uninstall must reject symlink target")
        #expect(FileManager.default.fileExists(atPath: mockSourceApp.path))

        // Force mode unlinks ONLY the symlink itself without touching mockSourceApp
        _ = try await service.executeUninstall(
            appName: "MockTarget.app",
            mode: .force,
            selection: .forceAll,
            protectedSourcePaths: [mockSourceApp.path]
        )
        #expect(FileManager.default.fileExists(atPath: mockSourceApp.path))

        // 7. Invalid appName injection defense (C3/H2)
        var badNameBlocked = false
        do {
            _ = try await builder.buildIsolatedCopyAsync(
                sourceAppURL: mockSourceApp,
                payloads: payloads,
                targetAppName: "../sing-box",
                mode: .standard,
                processController: mockProc
            )
        } catch RuntimeBuilderError.stageFailed(.stagingCopy, _) {
            badNameBlocked = true
        }
        #expect(badNameBlocked, "RuntimeBuilder must reject path-traversal targetAppName")

        // 8. Parent directory symlink escape defense (C3): replacing runtime/ with symlink to protected dir MUST fail closed
        let fakeHostAppsDir = tempRoot.appendingPathComponent("fake-host-apps", isDirectory: true)
        let fakeHostApp = fakeHostAppsDir.appendingPathComponent("MockTarget.app", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeHostApp, withIntermediateDirectories: true)
        try Data("host-sentinel".utf8).write(to: fakeHostApp.appendingPathComponent("sentinel.txt"))

        try FileManager.default.removeItem(at: paths.runtimeDirectoryURL)
        try FileManager.default.createSymbolicLink(at: paths.runtimeDirectoryURL, withDestinationURL: fakeHostAppsDir)

        var parentSymlinkBlocked = false
        do {
            _ = try await service.executeUninstall(
                appName: "MockTarget.app",
                mode: .force,
                selection: .forceAll,
                protectedSourcePaths: [mockSourceApp.path]
            )
        } catch RuntimeMaintenanceError.symlinkEscapeDetected {
            parentSymlinkBlocked = true
        }
        #expect(parentSymlinkBlocked, "Force uninstall must block when runtime/ parent directory itself is a symlink")
        #expect(FileManager.default.fileExists(atPath: fakeHostApp.appendingPathComponent("sentinel.txt").path))

        // Restore real runtime directory for telemetry rebind check
        _ = unlink(paths.runtimeDirectoryURL.path)
        try paths.ensureBaseDirectories()

        // 9. Telemetry receiver suspend -> external purge -> resume rebind check (C1)
        let receiver = InterposeTelemetryReceiver(
            socketURL: paths.interposeTelemetrySocketURL,
            tokenURL: paths.telemetryTokenURL,
            capacity: 32
        )
        receiver.start()
        defer { receiver.stopSync() }
        for _ in 0..<50 where receiver.currentSnapshotSync().receiverState != .listening {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(receiver.currentSnapshotSync().receiverState == .listening)
        let tokenBefore = try InterposeTelemetryTokenStore.loadOrCreate(at: paths.telemetryTokenURL)

        let wasPaused = receiver.suspendForExternalPurgeSync()
        #expect(!wasPaused)
        _ = try await service.executeUninstall(
            appName: "MockTarget.app",
            mode: .force,
            selection: .forceAll,
            protectedSourcePaths: [mockSourceApp.path]
        )
        #expect(!FileManager.default.fileExists(atPath: paths.telemetryTokenURL.path))
        #expect(!FileManager.default.fileExists(atPath: paths.interposeTelemetrySocketURL.path))

        receiver.resumeAfterExternalPurge(wasPaused: wasPaused)
        for _ in 0..<50 where receiver.currentSnapshotSync().receiverState != .listening {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(receiver.currentSnapshotSync().receiverState == .listening)
        let tokenAfter = try InterposeTelemetryTokenStore.loadOrCreate(at: paths.telemetryTokenURL)
        #expect(tokenAfter != 0)
        #expect(tokenAfter != tokenBefore)
        #expect(FileManager.default.fileExists(atPath: paths.interposeTelemetrySocketURL.path))
    }
}
