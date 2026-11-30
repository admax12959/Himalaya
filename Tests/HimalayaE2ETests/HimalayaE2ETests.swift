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

        #expect(stageBox.all() == RuntimeBuildStage.allCases)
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
}
