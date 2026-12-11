public import Foundation
public import HimalayaCore
import Darwin
import os

public struct AppLogSnapshot: Sendable, Equatable {
    public let entries: [AppLogEntry]
    public let capacity: Int
    public let totalWritten: UInt64
    public let evictedCount: UInt64
    public let minimumLevel: AppLogLevel
    public let revision: UInt64
    public let logFileURL: URL

    public init(
        entries: [AppLogEntry],
        capacity: Int,
        totalWritten: UInt64,
        evictedCount: UInt64,
        minimumLevel: AppLogLevel,
        revision: UInt64,
        logFileURL: URL
    ) {
        self.entries = entries
        self.capacity = capacity
        self.totalWritten = totalWritten
        self.evictedCount = evictedCount
        self.minimumLevel = minimumLevel
        self.revision = revision
        self.logFileURL = logFileURL
    }
}

/// Redacts sensitive credentials, query tokens, Bearer headers, home paths, and non-loopback IPv4 literals.
public enum AppLogRedactor {
    public static func redact(_ message: String) -> String {
        guard !message.isEmpty else { return message }
        // Compile-time validated Swift regex literals (zero runtime `try!` and zero non-Sendable static state).
        var output = message.replacing(/([A-Za-z][A-Za-z0-9+.-]*:\/\/)([^\s\/@?#]+)@/) { match in
            "\(match.output.1)***@"
        }
        output = output.replacing(
            /([?&](?:[A-Za-z0-9._-]*[_-])?(?:token|password|key|secret|auth)=)([^&#\s"'<>]+)/.ignoresCase()
        ) { match in
            "\(match.output.1)***"
        }
        output = output.replacing(/\b(Bearer\s+)([^\s"';,]+)/.ignoresCase()) { match in
            "\(match.output.1)***"
        }
        return output
    }

    /// Replaces `homePath` with `~` only on strict path boundaries so `/home/al` never mangles `/home/alice`.
    public static func redactHomePath(_ message: String, homePath: String) -> String {
        let trimmed = homePath.hasSuffix("/") && homePath.count > 1
            ? String(homePath.dropLast())
            : homePath
        guard !message.isEmpty, !trimmed.isEmpty, trimmed != "/" else { return message }

        var result = ""
        var cursor = message.startIndex
        while let range = message.range(of: trimmed, range: cursor..<message.endIndex) {
            let isLeadingBoundary: Bool
            if range.lowerBound == message.startIndex {
                isLeadingBoundary = true
            } else {
                let prevChar = message[message.index(before: range.lowerBound)]
                isLeadingBoundary = prevChar.isWhitespace
                    || prevChar == "="
                    || prevChar == ":"
                    || prevChar == "\""
                    || prevChar == "'"
                    || prevChar == ","
                    || prevChar == ";"
                    || prevChar == "("
                    || prevChar == "["
                    || prevChar == "{"
            }

            let after = range.upperBound
            let isTrailingBoundary: Bool
            if after == message.endIndex {
                isTrailingBoundary = true
            } else {
                let nextChar = message[after]
                isTrailingBoundary = nextChar == "/"
                    || nextChar.isWhitespace
                    || nextChar == "\""
                    || nextChar == "'"
                    || nextChar == ","
                    || nextChar == ";"
                    || nextChar == ")"
                    || nextChar == "]"
                    || nextChar == "}"
                    || nextChar == ":"
            }

            if isLeadingBoundary && isTrailingBoundary {
                result.append(contentsOf: message[cursor..<range.lowerBound])
                result.append("~")
            } else {
                result.append(contentsOf: message[cursor..<range.upperBound])
            }
            cursor = range.upperBound
        }
        result.append(contentsOf: message[cursor..<message.endIndex])
        return result
    }

    /// Redacts valid non-loopback IPv4 literals while preserving `127.x.x.x` and `0.0.0.0`.
    public static func redactNonLoopbackIPv4(
        _ message: String,
        placeholder: String = "<redacted-ip>"
    ) -> String {
        guard !message.isEmpty else { return message }
        var result = ""
        var cursor = message.startIndex

        for match in message.matches(of: /\d{1,3}\.\d{1,3}\.\d{1,3}\.\d{1,3}/) {
            let range = match.range
            let beforeOK: Bool
            if range.lowerBound == message.startIndex {
                beforeOK = true
            } else {
                let prev = message[message.index(before: range.lowerBound)]
                beforeOK = !(prev.isASCII && (prev.isLetter || prev.isNumber || prev == "_" || prev == "."))
            }

            let afterOK: Bool
            if range.upperBound == message.endIndex {
                afterOK = true
            } else {
                let next = message[range.upperBound]
                if next.isASCII && (next.isLetter || next.isNumber || next == "_") {
                    afterOK = false
                } else if next == "." {
                    let afterDot = message.index(after: range.upperBound)
                    afterOK = afterDot == message.endIndex || !(message[afterDot].isASCII && message[afterDot].isNumber)
                } else {
                    afterOK = true
                }
            }

            let candidate = String(message[range])
            let octets = candidate.split(separator: ".").compactMap { Int($0) }
            let shouldRedact = beforeOK
                && afterOK
                && octets.count == 4
                && octets.allSatisfy { $0 >= 0 && $0 <= 255 }
                && octets[0] != 127
                && candidate != "0.0.0.0"

            result.append(contentsOf: message[cursor..<range.lowerBound])
            result.append(shouldRedact ? placeholder : candidate)
            cursor = range.upperBound
        }

        result.append(contentsOf: message[cursor..<message.endIndex])
        return result
    }
}

/// Global thread-safe logging engine backed by an in-memory `CircularLogBuffer`,
/// synchronous `os.Logger` forwarding, and serial FIFO JSONL disk persistence with
/// automatic circular overwrite (`0600`, `O_NOFOLLOW`, atomic rename).
public final class AppLogCenter: Sendable {
    /// Detects test runners and non-interactive CLI/smoke modes so `AppLogCenter.shared`
    /// never pollutes or overwrites the host user's `himalaya.log`.
    public static var isNonInteractiveOrTestEnvironment: Bool {
        let processInfo = ProcessInfo.processInfo
        let env = processInfo.environment
        let args = processInfo.arguments
        let procName = processInfo.processName
        return NSClassFromString("XCTestCase") != nil
            || env["XCTestConfigurationFilePath"] != nil
            || env["HIMALAYA_TEST_SANDBOX"] != nil
            || env["SWIFT_TESTING_ENABLED"] != nil
            || procName.hasSuffix("PackageTests")
            || procName.hasSuffix("Tests")
            || procName.contains("xctest")
            || procName.contains("swiftpm-testing")
            || args.contains("--cli-status")
            || args.contains("--dump-ui-snapshots")
            || args.contains("--gui-smoke")
    }

    public static let shared = AppLogCenter(
        enableDiskPersistence: !AppLogCenter.isNonInteractiveOrTestEnvironment
    )

    public let paths: AppSupportPaths
    public let capacity: Int
    public let maxDiskBytes: Int
    public let highWaterLines: Int
    public let highWaterDiskBytes: Int
    public let enableDiskPersistence: Bool

    private struct CoreState: Sendable {
        var buffer: CircularLogBuffer
        var minimumLevel: AppLogLevel
        var revision: UInt64 = 0
        var nextEntryID: UInt64 = 1
        var observers: [UUID: @Sendable () -> Void] = [:]
    }

    private struct DiskState: Sendable {
        var retainedLines: [Data] = []
        var totalBytes: Int = 0
        var compactionCount: UInt64 = 0
        var directAppendCount: UInt64 = 0
    }

    /// Reused JSONEncoder exclusively owned and invoked on the serial `persistenceQueue`.
    private final class SerialJSONLineEncoder: @unchecked Sendable {
        private let encoder: JSONEncoder

        init() {
            let enc = JSONEncoder()
            enc.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            enc.dateEncodingStrategy = .custom { date, encoder in
                var container = encoder.singleValueContainer()
                try container.encode(AppLogCenter.formatTimestamp(date))
            }
            self.encoder = enc
        }

        func encodeLine(_ entry: AppLogEntry) -> Data? {
            do {
                var data = try encoder.encode(entry)
                data.append(0x0A)
                return data
            } catch {
                AppLogCenter.internalLogger.error("Failed encoding app log entry: \(error.localizedDescription, privacy: .private)")
                return nil
            }
        }
    }

    private let state: OSAllocatedUnfairLock<CoreState>
    private let diskState: OSAllocatedUnfairLock<DiskState>
    private let persistenceQueue: FIFOPersistenceQueue
    private let persistenceEncoder: SerialJSONLineEncoder
    private let osLoggers: [AppLogCategory: Logger]
    private static let internalLogger = Logger(subsystem: "dev.himalaya.infra", category: "AppLogCenter")

    /// Canonicalizes a file URL by resolving symlinks component-by-component, including
    /// dangling symlinks whose target does not yet exist on disk. Bounded to `maxRedirects`
    /// expansions so cyclic symlinks always terminate cleanly.
    public static func canonicalFileURLResolvingDanglingSymlinks(_ url: URL) -> URL {
        guard url.isFileURL else {
            return url.standardizedFileURL
        }
        let startPath = url.absoluteURL.path
        guard startPath.hasPrefix("/") else {
            return url.standardizedFileURL
        }

        let maxRedirects = 40
        var remainingRedirects = maxRedirects
        var resolvedComponents: [String] = []
        var pendingReversed: [String] = startPath
            .split(separator: "/", omittingEmptySubsequences: true)
            .reversed()
            .map(String.init)

        while let component = pendingReversed.popLast() {
            if component == "." {
                continue
            }
            if component == ".." {
                if !resolvedComponents.isEmpty {
                    resolvedComponents.removeLast()
                }
                continue
            }

            let candidatePath = resolvedComponents.isEmpty
                ? "/\(component)"
                : "/\(resolvedComponents.joined(separator: "/"))/\(component)"

            if remainingRedirects > 0 {
                var st = stat()
                if lstat(candidatePath, &st) == 0,
                   (st.st_mode & S_IFMT) == S_IFLNK,
                   let target = try? FileManager.default.destinationOfSymbolicLink(atPath: candidatePath),
                   !target.isEmpty
                {
                    remainingRedirects -= 1
                    if target.hasPrefix("/") {
                        resolvedComponents.removeAll(keepingCapacity: true)
                    }
                    let targetComponents = target.split(separator: "/", omittingEmptySubsequences: true)
                    pendingReversed.append(contentsOf: targetComponents.reversed().map(String.init))
                    continue
                }
            }

            resolvedComponents.append(component)
        }

        let finalPath = resolvedComponents.isEmpty
            ? "/"
            : "/" + resolvedComponents.joined(separator: "/")
        return URL(fileURLWithPath: finalPath, isDirectory: finalPath == "/")
    }

    public init(
        paths: AppSupportPaths = AppSupportPaths(),
        capacity: Int = 2000,
        maxDiskBytes: Int = 2 * 1024 * 1024,
        minimumLevel: AppLogLevel = .info,
        enableDiskPersistence: Bool = true
    ) {
        let clampedCapacity = max(1, capacity)
        let clampedMaxBytes = max(256, maxDiskBytes)
        let resolvedCandidateRoot = Self.canonicalFileURLResolvingDanglingSymlinks(paths.rootURL)
        let resolvedHostDefaultRoot = Self.canonicalFileURLResolvingDanglingSymlinks(AppSupportPaths().rootURL)
        let isHostDefaultPath = (resolvedCandidateRoot == resolvedHostDefaultRoot)
        let effectiveDiskPersistence = (Self.isNonInteractiveOrTestEnvironment && isHostDefaultPath)
            ? false
            : enableDiskPersistence

        self.paths = paths
        self.capacity = clampedCapacity
        self.maxDiskBytes = clampedMaxBytes
        self.highWaterLines = clampedCapacity + max(1, clampedCapacity / 4)
        self.highWaterDiskBytes = clampedMaxBytes + max(1024, clampedMaxBytes / 4)
        self.enableDiskPersistence = effectiveDiskPersistence
        self.persistenceQueue = FIFOPersistenceQueue(label: "dev.himalaya.logging.fifo")
        self.persistenceEncoder = SerialJSONLineEncoder()

        var loggers: [AppLogCategory: Logger] = [:]
        for cat in AppLogCategory.allCases {
            loggers[cat] = Logger(subsystem: "dev.himalaya.app", category: cat.rawValue)
        }
        self.osLoggers = loggers

        var initialBuffer = CircularLogBuffer(capacity: clampedCapacity)
        var initialNextID: UInt64 = 1
        var initialDiskLines: [Data] = []
        var initialDiskBytes = 0

        if effectiveDiskPersistence, FileManager.default.fileExists(atPath: paths.appLogURL.path) {
            if let loaded = Self.loadPersistedLines(
                from: paths.appLogURL,
                capacity: clampedCapacity,
                maxDiskBytes: clampedMaxBytes
            ) {
                for entry in loaded.entries {
                    initialBuffer.append(entry)
                    if entry.id >= initialNextID {
                        initialNextID = entry.id &+ 1
                    }
                }
                initialDiskLines = loaded.lines
                initialDiskBytes = loaded.totalBytes
            }
        }

        self.state = OSAllocatedUnfairLock(
            initialState: CoreState(
                buffer: initialBuffer,
                minimumLevel: minimumLevel,
                revision: 0,
                nextEntryID: initialNextID,
                observers: [:]
            )
        )
        self.diskState = OSAllocatedUnfairLock(
            initialState: DiskState(
                retainedLines: initialDiskLines,
                totalBytes: initialDiskBytes
            )
        )
    }

    public var minimumLevel: AppLogLevel {
        get {
            state.withLock { $0.minimumLevel }
        }
        set {
            let observers = state.withLock { core -> [@Sendable () -> Void] in
                guard core.minimumLevel != newValue else { return [] }
                core.minimumLevel = newValue
                core.revision &+= 1
                return Array(core.observers.values)
            }
            for observer in observers {
                observer()
            }
        }
    }

    public func log(
        _ level: AppLogLevel,
        category: AppLogCategory,
        source: String,
        _ message: String
    ) {
        let now = Date()
        let redactedMessage = AppLogRedactor.redact(message)
        let result = state.withLock { core -> (entry: AppLogEntry, observers: [@Sendable () -> Void])? in
            guard level >= core.minimumLevel else { return nil }
            let entry = AppLogEntry(
                id: core.nextEntryID,
                timestamp: now,
                level: level,
                category: category,
                source: source,
                message: redactedMessage
            )
            core.nextEntryID &+= 1
            core.buffer.append(entry)
            core.revision &+= 1
            return (entry, Array(core.observers.values))
        }

        guard let (entry, observers) = result else {
            return
        }

        forwardToOSLogger(entry)

        if enableDiskPersistence {
            let logURL = paths.appLogURL
            let pathsRef = paths
            let maxLines = capacity
            let maxBytes = maxDiskBytes
            let highLines = highWaterLines
            let highBytes = highWaterDiskBytes
            let diskBox = diskState
            let encoderBox = persistenceEncoder

            persistenceQueue.enqueue {
                guard let lineData = encoderBox.encodeLine(entry) else {
                    return
                }
                Self.persistAppendedLine(
                    lineData,
                    to: logURL,
                    paths: pathsRef,
                    maxLines: maxLines,
                    maxDiskBytes: maxBytes,
                    highWaterLines: highLines,
                    highWaterBytes: highBytes,
                    diskState: diskBox
                )
            }
        }

        for observer in observers {
            observer()
        }
    }

    public func debug(category: AppLogCategory, source: String, _ message: String) {
        log(.debug, category: category, source: source, message)
    }

    public func info(category: AppLogCategory, source: String, _ message: String) {
        log(.info, category: category, source: source, message)
    }

    public func warning(category: AppLogCategory, source: String, _ message: String) {
        log(.warning, category: category, source: source, message)
    }

    public func error(category: AppLogCategory, source: String, _ message: String) {
        log(.error, category: category, source: source, message)
    }

    public func clear() {
        let observers = state.withLock { core -> [@Sendable () -> Void] in
            core.buffer.clear()
            core.revision &+= 1
            return Array(core.observers.values)
        }

        if enableDiskPersistence {
            let logURL = paths.appLogURL
            let pathsRef = paths
            let diskBox = diskState

            persistenceQueue.enqueue {
                diskBox.withLock { disk in
                    disk.retainedLines.removeAll(keepingCapacity: false)
                    disk.totalBytes = 0
                }
                do {
                    try pathsRef.ensureBaseDirectories()
                    try AtomicFileStore.writeAtomically(Data(), to: logURL, permissions: 0o600)
                } catch {
                    Self.internalLogger.error("Failed clearing app log file: \(error.localizedDescription, privacy: .private)")
                }
            }
        }

        for observer in observers {
            observer()
        }
    }

    public func snapshot() -> AppLogSnapshot {
        state.withLock { core in
            AppLogSnapshot(
                entries: core.buffer.entries,
                capacity: core.buffer.capacity,
                totalWritten: core.buffer.totalWritten,
                evictedCount: core.buffer.evictedCount,
                minimumLevel: core.minimumLevel,
                revision: core.revision,
                logFileURL: paths.appLogURL
            )
        }
    }

    @discardableResult
    public func addObserver(_ handler: @escaping @Sendable () -> Void) -> UUID {
        let id = UUID()
        state.withLock { core in
            core.observers[id] = handler
        }
        return id
    }

    public func removeObserver(_ id: UUID) {
        state.withLock { core in
            _ = core.observers.removeValue(forKey: id)
        }
    }

    public func exportPlainText(entries: [AppLogEntry]) -> String {
        entries.map { entry in
            let ts = Self.formatTimestamp(entry.timestamp)
            return "\(ts) [\(entry.level.shortCode)] [\(entry.category.rawValue)] \(entry.source): \(entry.message)"
        }.joined(separator: "\n")
    }

    /// Waits for all queued JSONL disk writes and clear operations to finish.
    public func flushPersistence() async {
        await persistenceQueue.flush()
    }

    /// Bounded synchronous drain for `applicationWillTerminate` so final upgrade/exit logs
    /// are persisted to `himalaya.log` before process exit without risking a hang.
    @discardableResult
    public func flushPersistenceSynchronously(timeoutMs: Int = 250) -> Bool {
        guard enableDiskPersistence else { return true }
        return persistenceQueue.flushSynchronously(timeoutMs: timeoutMs)
    }

    /// Number of full-file atomic compaction rewrites performed by the disk persistence queue.
    public var diskCompactionCount: UInt64 {
        diskState.withLock { $0.compactionCount }
    }

    /// Number of O(1) direct `O_APPEND` single-line writes performed by the disk persistence queue.
    public var diskDirectAppendCount: UInt64 {
        diskState.withLock { $0.directAppendCount }
    }

    // MARK: - Internal Forwarding & JSONL Persistence

    private func forwardToOSLogger(_ entry: AppLogEntry) {
        let logger = osLoggers[entry.category] ?? Self.internalLogger
        switch entry.level {
        case .debug:
            logger.debug("[\(entry.source, privacy: .public)] \(entry.message, privacy: .private)")
        case .info:
            logger.info("[\(entry.source, privacy: .public)] \(entry.message, privacy: .private)")
        case .warning:
            logger.warning("[\(entry.source, privacy: .public)] \(entry.message, privacy: .private)")
        case .error:
            logger.error("[\(entry.source, privacy: .public)] \(entry.message, privacy: .private)")
        }
    }

    private static let iso8601FractionalStyle = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
    private static let iso8601WholeStyle = Date.ISO8601FormatStyle(includingFractionalSeconds: false)

    private static func formatTimestamp(_ date: Date) -> String {
        iso8601FractionalStyle.format(date)
    }

    private static func makeLogLineDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            if let str = try? container.decode(String.self) {
                if let parsed = try? Self.iso8601FractionalStyle.parse(str) {
                    return parsed
                }
                if let parsed = try? Self.iso8601WholeStyle.parse(str) {
                    return parsed
                }
            }
            if let seconds = try? container.decode(Double.self) {
                return Date(timeIntervalSinceReferenceDate: seconds)
            }
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid timestamp in app log entry")
        }
        return decoder
    }

    private struct LoadedDiskLog {
        let entries: [AppLogEntry]
        let lines: [Data]
        let totalBytes: Int
    }

    private static func loadPersistedLines(
        from url: URL,
        capacity: Int,
        maxDiskBytes: Int
    ) -> LoadedDiskLog? {
        let rawData: Data
        do {
            rawData = try AtomicFileStore.readData(at: url)
        } catch {
            internalLogger.warning("Failed reading persisted app log at \(url.path, privacy: .private): \(error.localizedDescription, privacy: .private)")
            return nil
        }
        guard !rawData.isEmpty else {
            return LoadedDiskLog(entries: [], lines: [], totalBytes: 0)
        }

        let decoder = makeLogLineDecoder()
        var decodedPairs: [(entry: AppLogEntry, lineData: Data)] = []
        var skippedCorruptLines = 0
        let newline: UInt8 = 0x0A
        for slice in rawData.split(separator: newline, omittingEmptySubsequences: true) {
            let lineWithoutNewline = Data(slice)
            guard let entry = try? decoder.decode(AppLogEntry.self, from: lineWithoutNewline) else {
                skippedCorruptLines += 1
                continue
            }
            var lineWithNewline = lineWithoutNewline
            lineWithNewline.append(newline)
            decodedPairs.append((entry, lineWithNewline))
        }

        if skippedCorruptLines > 0 {
            internalLogger.warning("Skipped \(skippedCorruptLines) corrupted line(s) while loading persisted app log")
        }

        var totalBytes = decodedPairs.reduce(0) { $0 + $1.lineData.count }
        var dropCount = 0
        var remainingCount = decodedPairs.count
        while dropCount < decodedPairs.count && (remainingCount > capacity || totalBytes > maxDiskBytes) {
            totalBytes -= decodedPairs[dropCount].lineData.count
            remainingCount -= 1
            dropCount += 1
        }
        let retained = dropCount > 0 ? Array(decodedPairs[dropCount...]) : decodedPairs

        return LoadedDiskLog(
            entries: retained.map(\.entry),
            lines: retained.map(\.lineData),
            totalBytes: totalBytes
        )
    }

    private static func persistAppendedLine(
        _ lineData: Data,
        to url: URL,
        paths: AppSupportPaths,
        maxLines: Int,
        maxDiskBytes: Int,
        highWaterLines: Int,
        highWaterBytes: Int,
        diskState: OSAllocatedUnfairLock<DiskState>
    ) {
        enum WriteAction {
            case appendSingle(Data)
            case rewriteAll(Data)
        }

        let fileExists = access(url.path, F_OK) == 0

        let action: WriteAction = diskState.withLock { disk in
            let projectedLines = disk.retainedLines.count + 1
            let projectedBytes = disk.totalBytes + lineData.count

            if fileExists && projectedLines <= highWaterLines && projectedBytes <= highWaterBytes {
                disk.retainedLines.append(lineData)
                disk.totalBytes = projectedBytes
                disk.directAppendCount &+= 1
                return .appendSingle(lineData)
            }

            disk.retainedLines.append(lineData)
            disk.totalBytes = projectedBytes

            // Single-pass index scan + one slice replacement (zero O(N²) removeFirst() loops).
            var dropCount = 0
            var remainingCount = disk.retainedLines.count
            var remainingBytes = disk.totalBytes
            while dropCount < disk.retainedLines.count && (remainingCount > maxLines || remainingBytes > maxDiskBytes) {
                remainingBytes -= disk.retainedLines[dropCount].count
                remainingCount -= 1
                dropCount += 1
            }
            if dropCount > 0 {
                disk.retainedLines = Array(disk.retainedLines[dropCount...])
                disk.totalBytes = remainingBytes
            }
            disk.compactionCount &+= 1

            var combined = Data()
            combined.reserveCapacity(disk.totalBytes)
            for line in disk.retainedLines {
                combined.append(line)
            }
            return .rewriteAll(combined)
        }

        do {
            try paths.ensureBaseDirectories()
            try AtomicFileStore.rejectIfSymlink(at: url)

            switch action {
            case .appendSingle(let line):
                if !appendLineDirect(line, to: url) {
                    let fullPayload = diskState.withLock { disk -> Data in
                        disk.compactionCount &+= 1
                        var combined = Data()
                        combined.reserveCapacity(disk.totalBytes)
                        for item in disk.retainedLines {
                            combined.append(item)
                        }
                        return combined
                    }
                    try AtomicFileStore.writeAtomically(fullPayload, to: url, permissions: 0o600)
                }
            case .rewriteAll(let payload):
                try AtomicFileStore.writeAtomically(payload, to: url, permissions: 0o600)
            }
        } catch {
            internalLogger.error("Failed persisting app log line: \(error.localizedDescription, privacy: .private)")
        }
    }

    private static func appendLineDirect(_ line: Data, to url: URL) -> Bool {
        let fd = open(url.path, O_WRONLY | O_APPEND | O_NOFOLLOW)
        guard fd >= 0 else {
            return false
        }
        defer { _ = close(fd) }
        _ = fchmod(fd, 0o600)

        return line.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return true }
            var offset = 0
            while offset < rawBuf.count {
                let written = write(fd, base.advanced(by: offset), rawBuf.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                offset += written
            }
            return true
        }
    }
}
