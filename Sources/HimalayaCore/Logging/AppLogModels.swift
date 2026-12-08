public import Foundation

public enum AppLogLevel: Int, Codable, CaseIterable, Comparable, Sendable, Equatable, Hashable, Identifiable {
    case debug = 0
    case info = 1
    case warning = 2
    case error = 3

    public var id: Int { rawValue }

    public var shortCode: String {
        switch self {
        case .debug: return "DBG"
        case .info: return "INF"
        case .warning: return "WRN"
        case .error: return "ERR"
        }
    }

    public var displayName: String {
        switch self {
        case .debug: return "Debug"
        case .info: return "Info"
        case .warning: return "Warning"
        case .error: return "Error"
        }
    }

    public static func < (lhs: AppLogLevel, rhs: AppLogLevel) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

public enum AppLogCategory: String, Codable, CaseIterable, Sendable, Equatable, Hashable, Identifiable {
    case app
    case proxy
    case diagnostics
    case antigravity
    case compute
    case storage
    case system

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .app: return "App"
        case .proxy: return "Proxy"
        case .diagnostics: return "Diagnostics"
        case .antigravity: return "Antigravity"
        case .compute: return "Compute"
        case .storage: return "Storage"
        case .system: return "System"
        }
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        let rawValue = try container.decode(String.self)
        if let decoded = AppLogCategory(rawValue: rawValue) {
            self = decoded
            return
        }
        // Backward-compatible deterministic fallback for historical v1 JSONL log records.
        switch rawValue {
        case "singBox":
            self = .proxy
        case "runtime":
            self = .antigravity
        default:
            self = .app
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

public struct AppLogEntry: Codable, Sendable, Equatable, Hashable, Identifiable {
    public let id: UInt64
    public let timestamp: Date
    public let level: AppLogLevel
    public let category: AppLogCategory
    public let source: String
    public let message: String

    public init(
        id: UInt64,
        timestamp: Date = Date(),
        level: AppLogLevel,
        category: AppLogCategory,
        source: String,
        message: String
    ) {
        self.id = id
        self.timestamp = timestamp
        self.level = level
        self.category = category
        self.source = source
        self.message = message
    }
}

/// Fixed-capacity FIFO circular buffer that overwrites the oldest log entries once full.
public struct CircularLogBuffer: Sendable, Equatable {
    public let capacity: Int
    public private(set) var totalWritten: UInt64 = 0
    public private(set) var evictedCount: UInt64 = 0

    private var storage: [AppLogEntry?]
    private var head: Int = 0
    private var countStorage: Int = 0
    private var nextSequenceID: UInt64 = 1

    public init(capacity: Int = 2000) {
        let clamped = max(1, capacity)
        self.capacity = clamped
        self.storage = Array(repeating: nil, count: clamped)
    }

    public var count: Int {
        countStorage
    }

    public var isEmpty: Bool {
        countStorage == 0
    }

    /// Returns stored entries ordered chronologically from oldest to newest.
    public var entries: [AppLogEntry] {
        guard countStorage > 0 else { return [] }
        var result: [AppLogEntry] = []
        result.reserveCapacity(countStorage)
        for offset in 0..<countStorage {
            let idx = (head + offset) % capacity
            if let entry = storage[idx] {
                result.append(entry)
            }
        }
        return result
    }

    public mutating func append(_ entry: AppLogEntry) {
        if countStorage < capacity {
            let tail = (head + countStorage) % capacity
            storage[tail] = entry
            countStorage += 1
        } else {
            storage[head] = entry
            head = (head + 1) % capacity
            evictedCount &+= 1
        }
        totalWritten &+= 1
        if entry.id >= nextSequenceID {
            nextSequenceID = entry.id &+ 1
        }
    }

    @discardableResult
    public mutating func append(
        level: AppLogLevel,
        category: AppLogCategory,
        source: String,
        message: String,
        timestamp: Date = Date()
    ) -> AppLogEntry {
        let entry = AppLogEntry(
            id: nextSequenceID,
            timestamp: timestamp,
            level: level,
            category: category,
            source: source,
            message: message
        )
        nextSequenceID &+= 1
        append(entry)
        return entry
    }

    public mutating func clear() {
        storage = Array(repeating: nil, count: capacity)
        head = 0
        countStorage = 0
        totalWritten = 0
        evictedCount = 0
    }

    public func filtered(
        minLevel: AppLogLevel,
        category: AppLogCategory?,
        searchQuery: String
    ) -> [AppLogEntry] {
        let trimmedQuery = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        return entries.filter { entry in
            guard entry.level >= minLevel else { return false }
            if let category, entry.category != category {
                return false
            }
            if !trimmedQuery.isEmpty {
                let matches = entry.message.localizedCaseInsensitiveContains(trimmedQuery)
                    || entry.source.localizedCaseInsensitiveContains(trimmedQuery)
                    || entry.category.rawValue.localizedCaseInsensitiveContains(trimmedQuery)
                    || entry.category.displayName.localizedCaseInsensitiveContains(trimmedQuery)
                    || entry.level.shortCode.localizedCaseInsensitiveContains(trimmedQuery)
                    || entry.level.displayName.localizedCaseInsensitiveContains(trimmedQuery)
                if !matches {
                    return false
                }
            }
            return true
        }
    }

    public static func == (lhs: CircularLogBuffer, rhs: CircularLogBuffer) -> Bool {
        lhs.capacity == rhs.capacity
            && lhs.totalWritten == rhs.totalWritten
            && lhs.evictedCount == rhs.evictedCount
            && lhs.entries == rhs.entries
    }
}
