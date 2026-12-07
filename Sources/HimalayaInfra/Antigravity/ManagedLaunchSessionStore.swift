public import Foundation
public import HimalayaCore
import Darwin

/// Kernel-level process creation timestamp (`proc_bsdinfo.pbi_start_tvsec` / `pbi_start_tvusec`).
/// Used alongside PID + UID + executable path to make PID-reuse collisions fail-closed.
public struct ProcessStartTimestamp: Codable, Sendable, Equatable, Hashable {
    public let tvSec: Int64
    public let tvUsec: Int32

    public init(tvSec: Int64, tvUsec: Int32) {
        self.tvSec = tvSec
        self.tvUsec = tvUsec
    }

    public var asDate: Date {
        Date(timeIntervalSince1970: Double(tvSec) + Double(tvUsec) / 1_000_000.0)
    }
}

/// Strictly read-only identity snapshot of a live local process.
public struct ProcessIdentitySnapshot: Sendable, Equatable, Hashable {
    public let pid: Int32
    public let uid: UInt32
    public let startTimestamp: ProcessStartTimestamp
    public let executablePath: String?

    public init(
        pid: Int32,
        uid: UInt32,
        startTimestamp: ProcessStartTimestamp,
        executablePath: String? = nil
    ) {
        self.pid = pid
        self.uid = uid
        self.startTimestamp = startTimestamp
        self.executablePath = executablePath
    }
}

/// Persisted record of a single Himalaya-launched Antigravity process (`app` or `cli`).
public struct ManagedLaunchSessionRecord: Codable, Sendable, Equatable, Hashable {
    public let target: AntigravityLaunchTarget
    public let pid: Int32
    public let startTimestamp: ProcessStartTimestamp
    public let ignitedAt: Date
    public let executablePath: String?
    public let bundleIdentifier: String?
    public let pidFilePath: String?

    public init(
        target: AntigravityLaunchTarget,
        pid: Int32,
        startTimestamp: ProcessStartTimestamp,
        ignitedAt: Date,
        executablePath: String? = nil,
        bundleIdentifier: String? = nil,
        pidFilePath: String? = nil
    ) {
        self.target = target
        self.pid = pid
        self.startTimestamp = startTimestamp
        self.ignitedAt = ignitedAt
        self.executablePath = executablePath
        self.bundleIdentifier = bundleIdentifier
        self.pidFilePath = pidFilePath
    }
}

/// Persisted ledger of Himalaya-managed Antigravity sessions (`managed-sessions.json`, `0600`).
public struct ManagedLaunchSessionLedger: Codable, Sendable, Equatable, Hashable {
    public static let currentSchemaVersion = 1

    public let schemaVersion: Int
    public var app: ManagedLaunchSessionRecord?
    public var cli: ManagedLaunchSessionRecord?

    public init(
        schemaVersion: Int = ManagedLaunchSessionLedger.currentSchemaVersion,
        app: ManagedLaunchSessionRecord? = nil,
        cli: ManagedLaunchSessionRecord? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.app = app
        self.cli = cli
    }

    public var isEmpty: Bool {
        app == nil && cli == nil
    }

    public func record(for target: AntigravityLaunchTarget) -> ManagedLaunchSessionRecord? {
        switch target {
        case .app: return app
        case .cli: return cli
        }
    }

    public mutating func setRecord(_ record: ManagedLaunchSessionRecord?, for target: AntigravityLaunchTarget) {
        switch target {
        case .app: app = record
        case .cli: cli = record
        }
    }
}

/// Strictly read-only Darwin process identity & command-line inspector for post-restart session reattach.
///
/// Hard Host Safety guarantees (`AGENTS.md`):
/// - Strictly read-only: NEVER kills, signals, modifies, or launches any process.
/// - Fail-closed against PID reuse: requires exact `(pid, uid, startTimestamp)` match (and executable path match when recorded).
/// - Fail-closed against non-managed instances: first-hop upgrade fallback ONLY adopts an `Antigravity.app`
///   process whose argv explicitly carries Himalaya-injected proxy flags (`--proxy-server=` and `--host-resolver-rules=MAP * ~NOTFOUND`).
public struct ManagedProcessInspector: Sendable {
    public typealias ProcessIdentityProvider = @Sendable (Int32) -> ProcessIdentitySnapshot?
    public typealias ProcessArgumentsProvider = @Sendable (Int32) -> [String]?
    public typealias RunningAppsProvider = @Sendable () -> [RunningAppSnapshot]
    public typealias CurrentUIDProvider = @Sendable () -> UInt32

    private let inspectIdentity: ProcessIdentityProvider
    private let readArguments: ProcessArgumentsProvider
    private let runningAppsProvider: RunningAppsProvider
    private let currentUIDProvider: CurrentUIDProvider

    public init(
        inspectIdentity: @escaping ProcessIdentityProvider,
        readArguments: @escaping ProcessArgumentsProvider,
        runningAppsProvider: @escaping RunningAppsProvider,
        currentUIDProvider: @escaping CurrentUIDProvider = { getuid() }
    ) {
        self.inspectIdentity = inspectIdentity
        self.readArguments = readArguments
        self.runningAppsProvider = runningAppsProvider
        self.currentUIDProvider = currentUIDProvider
    }

    public static func live() -> ManagedProcessInspector {
        ManagedProcessInspector(
            inspectIdentity: liveInspectIdentity,
            readArguments: liveReadArguments,
            runningAppsProvider: OriginalAppConflictDetector.liveRunningApplications,
            currentUIDProvider: { getuid() }
        )
    }

    public func inspect(pid: Int32) -> ProcessIdentitySnapshot? {
        guard pid > 0 else { return nil }
        return inspectIdentity(pid)
    }

    /// Returns `true` iff the persisted record still points to the exact same live process
    /// (same PID, same UID, same kernel creation timestamp, and matching executable path if recorded).
    public func verifyPersistedRecord(_ record: ManagedLaunchSessionRecord) -> Bool {
        guard record.pid > 0 else { return false }
        guard let live = inspectIdentity(record.pid) else { return false }
        guard live.uid == currentUIDProvider() else { return false }
        guard live.startTimestamp == record.startTimestamp else { return false }

        if let expectedPath = Self.normalizedPath(record.executablePath),
           let livePath = Self.normalizedPath(live.executablePath)
        {
            guard expectedPath == livePath else { return false }
        }
        return true
    }

    /// Checks whether a previously reattached process is still the exact same live process.
    public func isSameProcessAlive(pid: Int32, expectedStartTimestamp: ProcessStartTimestamp?) -> Bool {
        guard pid > 0 else { return false }
        guard let live = inspectIdentity(pid) else { return false }
        guard live.uid == currentUIDProvider() else { return false }
        if let expectedStartTimestamp {
            return live.startTimestamp == expectedStartTimestamp
        }
        return true
    }

    /// One-time upgrade fallback (e.g., upgrading from `v0.11.0` to `v0.11.1` before `managed-sessions.json` exists):
    /// searches running same-UID Antigravity.app instances and returns a record ONLY if its live argv
    /// carries Himalaya's exact proxy-isolation flags. Never adopts manually opened direct Antigravity instances.
    public func discoverLegacyHimalayaApp(
        selectedSourceApp: DiscoveredApp?
    ) -> ManagedLaunchSessionRecord? {
        let uid = currentUIDProvider()
        let expectedBundleID = selectedSourceApp?.bundleIdentifier?.lowercased()
        let expectedBundlePath = selectedSourceApp.map { $0.url.standardizedFileURL.path.lowercased() }

        let candidates = runningAppsProvider().filter { app in
            guard !app.isTerminated, app.pid > 0 else { return false }
            if let expectedBundlePath,
               let bundlePath = app.bundleURL?.standardizedFileURL.path.lowercased(),
               bundlePath == expectedBundlePath
            {
                return true
            }
            if let expectedBundleID,
               let bundleID = app.bundleIdentifier?.lowercased(),
               bundleID == expectedBundleID
            {
                return true
            }
            if let bundleID = app.bundleIdentifier?.lowercased(),
               bundleID.contains("antigravity")
            {
                return true
            }
            if let execName = app.executableURL?.lastPathComponent.lowercased(),
               execName == "antigravity"
            {
                return true
            }
            return false
        }

        for candidate in candidates {
            guard let snapshot = inspectIdentity(candidate.pid),
                  snapshot.uid == uid,
                  let argv = readArguments(candidate.pid),
                  Self.isHimalayaManagedAppArgv(argv)
            else {
                continue
            }
            return ManagedLaunchSessionRecord(
                target: .app,
                pid: candidate.pid,
                startTimestamp: snapshot.startTimestamp,
                ignitedAt: snapshot.startTimestamp.asDate,
                executablePath: snapshot.executablePath ?? candidate.executableURL?.standardizedFileURL.path,
                bundleIdentifier: candidate.bundleIdentifier ?? selectedSourceApp?.bundleIdentifier,
                pidFilePath: nil
            )
        }
        return nil
    }

    /// Strictly checks that argv contains BOTH Himalaya's proxy server flag and DNS leak-prevention flag.
    public static func isHimalayaManagedAppArgv(_ arguments: [String]) -> Bool {
        let hasProxyServer = arguments.contains { arg in
            guard arg.hasPrefix("--proxy-server=") else { return false }
            let value = arg.dropFirst("--proxy-server=".count).trimmingCharacters(in: .whitespacesAndNewlines)
            return !value.isEmpty
        }
        let hasHostResolverRules = arguments.contains { arg in
            arg == "--host-resolver-rules=MAP * ~NOTFOUND"
                || arg.hasPrefix("--host-resolver-rules=MAP * ~NOTFOUND,")
        }
        return hasProxyServer && hasHostResolverRules
    }

    /// Parses a raw Darwin `KERN_PROCARGS2` byte buffer into its `argv` array (fail-closed on malformed data).
    public static func parseKernProcArgs2(_ data: Data) -> [String]? {
        let int32Size = MemoryLayout<Int32>.size
        guard data.count >= int32Size else { return nil }

        let argc: Int32 = data.withUnsafeBytes { raw in
            raw.loadUnaligned(as: Int32.self)
        }
        guard argc > 0, argc <= 4096 else { return nil }

        return data.withUnsafeBytes { raw -> [String]? in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return nil }
            let count = data.count
            var cursor = int32Size

            // 1. Skip exec_path (NUL-terminated C string)
            while cursor < count, base[cursor] != 0 {
                cursor += 1
            }
            guard cursor < count else { return nil }

            // 2. Skip NUL padding between exec_path and argv[0]
            while cursor < count, base[cursor] == 0 {
                cursor += 1
            }
            guard cursor < count else { return nil }

            // 3. Read `argc` NUL-terminated argv strings
            var result: [String] = []
            result.reserveCapacity(Int(argc))
            for _ in 0..<Int(argc) {
                guard cursor < count else { break }
                let start = cursor
                while cursor < count, base[cursor] != 0 {
                    cursor += 1
                }
                let slice = UnsafeBufferPointer(start: base.advanced(by: start), count: cursor - start)
                result.append(String(decoding: slice, as: UTF8.self))
                if cursor < count {
                    cursor += 1 // consume NUL terminator
                }
            }
            return result.isEmpty ? nil : result
        }
    }

    private static func normalizedPath(_ path: String?) -> String? {
        guard let raw = path?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        return URL(fileURLWithPath: raw).resolvingSymlinksInPath().standardizedFileURL.path.lowercased()
    }

    // MARK: - Live Darwin Probes (Strictly Read-Only)

    public static func liveInspectIdentity(pid: Int32) -> ProcessIdentitySnapshot? {
        guard pid > 0 else { return nil }
        var bsdInfo = proc_bsdinfo()
        let expectedSize = Int32(MemoryLayout<proc_bsdinfo>.stride)
        let actualSize = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &bsdInfo, expectedSize)
        guard actualSize == expectedSize else { return nil }
        // Reject zombie processes (SZOMB == 5)
        guard bsdInfo.pbi_status != UInt32(SZOMB) else { return nil }

        let startTimestamp = ProcessStartTimestamp(
            tvSec: Int64(bsdInfo.pbi_start_tvsec),
            tvUsec: Int32(bsdInfo.pbi_start_tvusec)
        )

        var pathBuffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let pathLength = proc_pidpath(pid, &pathBuffer, UInt32(pathBuffer.count))
        let executablePath: String? = if pathLength > 0 {
            String(decoding: pathBuffer.prefix(Int(pathLength)).map { UInt8(bitPattern: $0) }, as: UTF8.self)
        } else {
            nil
        }

        return ProcessIdentitySnapshot(
            pid: pid,
            uid: bsdInfo.pbi_uid,
            startTimestamp: startTimestamp,
            executablePath: executablePath
        )
    }

    public static func liveReadArguments(pid: Int32) -> [String]? {
        guard pid > 0 else { return nil }
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size: Int = 0
        guard sysctl(&mib, UInt32(mib.count), nil, &size, nil, 0) == 0,
              size > MemoryLayout<Int32>.size,
              size <= 1_048_576
        else {
            return nil
        }
        var data = Data(count: size)
        let ok = data.withUnsafeMutableBytes { raw -> Bool in
            guard let ptr = raw.baseAddress else { return false }
            var outSize = size
            guard sysctl(&mib, UInt32(mib.count), ptr, &outSize, nil, 0) == 0 else {
                return false
            }
            size = outSize
            return true
        }
        guard ok, size > MemoryLayout<Int32>.size else { return nil }
        if size < data.count {
            data.removeSubrange(size..<data.count)
        }
        return parseKernProcArgs2(data)
    }
}

/// Serialized atomic persistence store for `managed-sessions.json` (`0600`).
public final class ManagedLaunchSessionStore: Sendable {
    public let fileURL: URL
    private let persistenceQueue: FIFOPersistenceQueue

    public init(
        fileURL: URL,
        persistenceQueue: FIFOPersistenceQueue = FIFOPersistenceQueue(label: "dev.himalaya.managed-sessions.fifo")
    ) {
        self.fileURL = fileURL.standardizedFileURL
        self.persistenceQueue = persistenceQueue
    }

    public convenience init(paths: AppSupportPaths = AppSupportPaths()) {
        self.init(fileURL: paths.managedSessionsURL)
    }

    /// Reads the persisted ledger synchronously; missing or corrupt files fail closed to an empty ledger.
    public func loadSync() -> ManagedLaunchSessionLedger {
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            return ManagedLaunchSessionLedger()
        }
        do {
            let decoded = try AtomicFileStore.readJSON(ManagedLaunchSessionLedger.self, from: fileURL)
            guard decoded.schemaVersion == ManagedLaunchSessionLedger.currentSchemaVersion else {
                return ManagedLaunchSessionLedger()
            }
            return decoded
        } catch {
            return ManagedLaunchSessionLedger()
        }
    }

    /// Persists the updated ledger on the FIFO queue using `0600` atomic rename (or removes the file when empty).
    public func saveAsync(_ ledger: ManagedLaunchSessionLedger) {
        let url = fileURL
        persistenceQueue.enqueue {
            if ledger.isEmpty {
                try? AtomicFileStore.rejectIfSymlink(at: url)
                try? FileManager.default.removeItem(at: url)
            } else {
                try? AtomicFileStore.writeJSON(ledger, to: url, permissions: 0o600)
            }
        }
    }

    /// Waits for all previously enqueued persistence writes to finish (for deterministic tests).
    public func flush() async {
        await persistenceQueue.flush()
    }
}
