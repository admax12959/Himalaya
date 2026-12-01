import AppKit
import Foundation
import HimalayaCore
import HimalayaInfra
import os
import SwiftUI

/// Explicit action confirmation state machine for Logs toolbar actions (zero loose booleans).
public enum LogsActionFeedback: Equatable, Sendable {
    case idle
    case copied
    case cleared
}

/// Explicit per-row single-entry copy confirmation state.
public enum LogEntryCopyFeedback: Equatable, Sendable {
    case idle
    case copied(UInt64)
}

@MainActor
@Observable
public final class LogsViewModel {
    public private(set) var snapshot: AppLogSnapshot
    public private(set) var actionFeedback: LogsActionFeedback = .idle
    public private(set) var entryCopyFeedback: LogEntryCopyFeedback = .idle
    /// Cached filtered entries ordered newest-first (zero allocation during scrolling).
    public private(set) var cachedFilteredEntries: [AppLogEntry] = []
    /// Monotonic revision incremented whenever `cachedFilteredEntries` changes for O(1) table diffing.
    public private(set) var filterRevision: UInt64 = 0

    /// Display-side minimum level filter (`nil` displays all captured levels).
    public var filterLevel: AppLogLevel? = nil {
        didSet {
            if oldValue != filterLevel {
                recomputeFilteredEntries()
            }
        }
    }
    /// Display-side module category filter (`nil` displays all categories).
    public var selectedCategory: AppLogCategory? = nil {
        didSet {
            if oldValue != selectedCategory {
                recomputeFilteredEntries()
            }
        }
    }
    /// Case-insensitive substring search across message, source, category, and level.
    public var searchQuery: String = "" {
        didSet {
            if oldValue != searchQuery {
                recomputeFilteredEntries()
            }
        }
    }

    @ObservationIgnored private let preferencesController: AppPreferencesController
    @ObservationIgnored private let logCenter: AppLogCenter
    @ObservationIgnored private let enableIO: Bool
    @ObservationIgnored private let observerTokenLock = OSAllocatedUnfairLock<UUID?>(initialState: nil)
    @ObservationIgnored private var isVisible: Bool = false
    @ObservationIgnored private var hasPendingRefresh: Bool = false
    @ObservationIgnored private var throttleRefreshTask: Task<Void, Never>?
    @ObservationIgnored private var formattedTimestampCache: [UInt64: String] = [:]
    @ObservationIgnored private var actionFeedbackTask: Task<Void, Never>?
    @ObservationIgnored private var entryCopyFeedbackTask: Task<Void, Never>?

    public init(
        preferencesController: AppPreferencesController,
        logCenter: AppLogCenter = .shared,
        enableIO: Bool = true,
        overrideSnapshot: AppLogSnapshot? = nil
    ) {
        self.preferencesController = preferencesController
        self.logCenter = logCenter
        self.enableIO = enableIO

        if let overrideSnapshot {
            self.snapshot = overrideSnapshot
        } else if enableIO {
            self.snapshot = logCenter.snapshot()
        } else {
            self.snapshot = Self.makeSampleSnapshot(
                minimumLevel: preferencesController.logLevel,
                logFileURL: logCenter.paths.appLogURL,
                evictedCount: 0
            )
        }
        self.rebuildTimestampCache(for: self.snapshot.entries)
        self.recomputeFilteredEntries()

        if enableIO {
            startObserving()
        }
    }

    deinit {
        stopObserving()
    }

    // MARK: - Global Output Level (Delegated to AppPreferencesController)

    public var globalLogLevel: AppLogLevel {
        get { preferencesController.logLevel }
        set { setGlobalLogLevel(newValue) }
    }

    public func setGlobalLogLevel(_ level: AppLogLevel) {
        guard preferencesController.logLevel != level else { return }
        preferencesController.setLogLevel(level)
        if enableIO {
            refreshSnapshot()
        } else {
            snapshot = AppLogSnapshot(
                entries: snapshot.entries,
                capacity: snapshot.capacity,
                totalWritten: snapshot.totalWritten,
                evictedCount: snapshot.evictedCount,
                minimumLevel: level,
                revision: snapshot.revision &+ 1,
                logFileURL: snapshot.logFileURL
            )
        }
    }

    // MARK: - Ring Buffer Stats & Filtered Stream

    public var entryCount: Int {
        snapshot.entries.count
    }

    public var capacity: Int {
        snapshot.capacity
    }

    public var evictedCount: UInt64 {
        snapshot.evictedCount
    }

    public var totalWritten: UInt64 {
        snapshot.totalWritten
    }

    public var logFileURL: URL {
        snapshot.logFileURL
    }

    public var isCopyConfirmed: Bool {
        actionFeedback == .copied
    }

    public var isClearConfirmed: Bool {
        actionFeedback == .cleared
    }

    public var copiedEntryID: UInt64? {
        if case .copied(let id) = entryCopyFeedback {
            return id
        }
        return nil
    }

    /// Filtered entries ordered newest-first for live operational debugging (backed by cache).
    public var filteredEntries: [AppLogEntry] {
        cachedFilteredEntries
    }

    // MARK: - Actions & Visibility-Gated Throttled Refresh

    public func setVisible(_ visible: Bool) {
        guard isVisible != visible else { return }
        isVisible = visible
        if visible {
            if hasPendingRefresh {
                hasPendingRefresh = false
                throttleRefreshTask?.cancel()
                throttleRefreshTask = nil
                refreshSnapshot()
            }
        } else {
            throttleRefreshTask?.cancel()
            throttleRefreshTask = nil
        }
    }

    public func formattedTimestamp(for entry: AppLogEntry) -> String {
        if let cached = formattedTimestampCache[entry.id] {
            return cached
        }
        let formatted = Self.formatTimestamp(entry.timestamp, calendar: Calendar.current)
        formattedTimestampCache[entry.id] = formatted
        return formatted
    }

    public func refreshSnapshot() {
        guard enableIO else { return }
        let latest = logCenter.snapshot()
        guard latest.revision != snapshot.revision || latest.entries.count != snapshot.entries.count else {
            return
        }
        rebuildTimestampCache(for: latest.entries)
        snapshot = latest
        recomputeFilteredEntries()
    }

    public func clearLogs() {
        if enableIO {
            logCenter.clear()
            hasPendingRefresh = false
            refreshSnapshot()
        } else {
            snapshot = AppLogSnapshot(
                entries: [],
                capacity: snapshot.capacity,
                totalWritten: 0,
                evictedCount: 0,
                minimumLevel: snapshot.minimumLevel,
                revision: snapshot.revision &+ 1,
                logFileURL: snapshot.logFileURL
            )
            formattedTimestampCache.removeAll(keepingCapacity: true)
            recomputeFilteredEntries()
        }
        flashActionFeedback(.cleared)
    }

    private func recomputeFilteredEntries() {
        let trimmedQuery = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let minDisplayLevel = filterLevel
        let categoryFilter = selectedCategory

        let nextEntries: [AppLogEntry]
        if minDisplayLevel == nil && categoryFilter == nil && trimmedQuery.isEmpty {
            nextEntries = Array(snapshot.entries.reversed())
        } else {
            var result: [AppLogEntry] = []
            result.reserveCapacity(snapshot.entries.count)

            for entry in snapshot.entries.reversed() {
                if let minDisplayLevel, entry.level < minDisplayLevel {
                    continue
                }
                if let categoryFilter, entry.category != categoryFilter {
                    continue
                }
                if !trimmedQuery.isEmpty {
                    let matches = entry.message.localizedCaseInsensitiveContains(trimmedQuery)
                        || entry.source.localizedCaseInsensitiveContains(trimmedQuery)
                        || entry.category.rawValue.localizedCaseInsensitiveContains(trimmedQuery)
                        || entry.category.displayName.localizedCaseInsensitiveContains(trimmedQuery)
                        || entry.level.shortCode.localizedCaseInsensitiveContains(trimmedQuery)
                        || entry.level.displayName.localizedCaseInsensitiveContains(trimmedQuery)
                    if !matches {
                        continue
                    }
                }
                result.append(entry)
            }
            nextEntries = result
        }

        if Self.areEntryListsEquivalent(cachedFilteredEntries, nextEntries) {
            return
        }
        cachedFilteredEntries = nextEntries
        filterRevision &+= 1
    }

    private static func areEntryListsEquivalent(
        _ lhs: [AppLogEntry],
        _ rhs: [AppLogEntry]
    ) -> Bool {
        guard lhs.count == rhs.count else { return false }
        for index in lhs.indices {
            if lhs[index].id != rhs[index].id || lhs[index] != rhs[index] {
                return false
            }
        }
        return true
    }

    public func copyVisibleLogs() {
        let visible = filteredEntries
        guard !visible.isEmpty else { return }
        let plainText = logCenter.exportPlainText(entries: visible)
        if enableIO {
            writeToPasteboard(plainText)
        }
        flashActionFeedback(.copied)
    }

    public func copySingleEntry(_ entry: AppLogEntry) {
        let plainText = logCenter.exportPlainText(entries: [entry])
        if enableIO {
            writeToPasteboard(plainText)
        }
        flashEntryCopyFeedback(entry.id)
    }

    public func revealLogFile() {
        guard enableIO else { return }
        let fileURL = snapshot.logFileURL
        if FileManager.default.fileExists(atPath: fileURL.path) {
            NSWorkspace.shared.activateFileViewerSelecting([fileURL])
            return
        }
        let parentURL = fileURL.deletingLastPathComponent()
        if FileManager.default.fileExists(atPath: parentURL.path) {
            NSWorkspace.shared.activateFileViewerSelecting([parentURL])
        }
    }

    // MARK: - Observer Lifecycle

    public func startObserving() {
        guard enableIO else { return }
        let alreadyObserving = observerTokenLock.withLock { $0 != nil }
        guard !alreadyObserving else { return }

        let token = logCenter.addObserver { [weak self] in
            Task { @MainActor [weak self] in
                self?.handleLogCenterDidChange()
            }
        }
        observerTokenLock.withLock { $0 = token }
    }

    private func handleLogCenterDidChange() {
        guard enableIO else { return }
        guard isVisible else {
            hasPendingRefresh = true
            return
        }
        hasPendingRefresh = true
        guard throttleRefreshTask == nil else { return }

        throttleRefreshTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(80))
            } catch {
                return
            }
            guard !Task.isCancelled, let self else { return }
            self.throttleRefreshTask = nil
            guard self.isVisible else { return }
            if self.hasPendingRefresh {
                self.hasPendingRefresh = false
                self.refreshSnapshot()
            }
        }
    }

    private func rebuildTimestampCache(for entries: [AppLogEntry]) {
        if entries.isEmpty {
            formattedTimestampCache.removeAll(keepingCapacity: true)
            return
        }
        var nextCache: [UInt64: String] = [:]
        nextCache.reserveCapacity(entries.count)
        let calendar = Calendar.current
        for entry in entries {
            if let existing = formattedTimestampCache[entry.id] {
                nextCache[entry.id] = existing
            } else {
                nextCache[entry.id] = Self.formatTimestamp(entry.timestamp, calendar: calendar)
            }
        }
        formattedTimestampCache = nextCache
    }

    private static func formatTimestamp(_ date: Date, calendar: Calendar) -> String {
        let comps = calendar.dateComponents([.hour, .minute, .second, .nanosecond], from: date)
        let hour = comps.hour ?? 0
        let minute = comps.minute ?? 0
        let second = comps.second ?? 0
        let millis = max(0, min(999, (comps.nanosecond ?? 0) / 1_000_000))
        return String(format: "%02d:%02d:%02d.%03d", hour, minute, second, millis)
    }

    public nonisolated func stopObserving() {
        let token = observerTokenLock.withLock { current -> UUID? in
            let existing = current
            current = nil
            return existing
        }
        if let token {
            logCenter.removeObserver(token)
        }
    }

    // MARK: - Sample Data for Zero-IO Previews, Snapshots & GUI Smoke

    public static func makeSampleSnapshot(
        minimumLevel: AppLogLevel = .info,
        logFileURL: URL = AppSupportPaths().appLogURL,
        evictedCount: UInt64 = 18
    ) -> AppLogSnapshot {
        let baseDate = Date(timeIntervalSince1970: 1_764_510_120) // Deterministic timestamp for snapshots
        let entries: [AppLogEntry] = [
            AppLogEntry(
                id: 101,
                timestamp: baseDate.addingTimeInterval(0.112),
                level: .info,
                category: .app,
                source: "HimalayaApp",
                message: "Application launched (version=1.0, logLevel=Info)"
            ),
            AppLogEntry(
                id: 102,
                timestamp: baseDate.addingTimeInterval(1.245),
                level: .debug,
                category: .singBox,
                source: "ManagedSingBoxController",
                message: "Validated sing-box config at 127.0.0.1:2081 (3 parsed nodes, routing=failClosed2081)"
            ),
            AppLogEntry(
                id: 103,
                timestamp: baseDate.addingTimeInterval(2.408),
                level: .info,
                category: .singBox,
                source: "ProxyHubViewModel",
                message: "Managed sing-box running on 127.0.0.1:2081 (pid=4242)"
            ),
            AppLogEntry(
                id: 104,
                timestamp: baseDate.addingTimeInterval(3.619),
                level: .info,
                category: .proxy,
                source: "ProxyHubViewModel",
                message: "Proxy health probe passed: 127.0.0.1:2081 (latency=14ms, socks5=true, http=true)"
            ),
            AppLogEntry(
                id: 105,
                timestamp: baseDate.addingTimeInterval(5.034),
                level: .warning,
                category: .antigravity,
                source: "AntigravityViewModel",
                message: "Original app direct launch intercepted; redirecting to isolated runtime copy"
            ),
            AppLogEntry(
                id: 106,
                timestamp: baseDate.addingTimeInterval(6.881),
                level: .info,
                category: .runtime,
                source: "AntigravityViewModel",
                message: "Pre-launch SOCKS5 gate passed; spawned isolated Antigravity.app (blockUDP=true)"
            ),
            AppLogEntry(
                id: 107,
                timestamp: baseDate.addingTimeInterval(8.190),
                level: .error,
                category: .proxy,
                source: "ProxyHealthProbe",
                message: "Probe timed out on 127.0.0.1:7897 after 1200ms (SOCKS5 handshake unreachable)"
            )
        ]

        let totalWritten = UInt64(entries.count) + evictedCount
        return AppLogSnapshot(
            entries: entries,
            capacity: 2000,
            totalWritten: totalWritten,
            evictedCount: evictedCount,
            minimumLevel: minimumLevel,
            revision: 1,
            logFileURL: logFileURL
        )
    }

    // MARK: - Private Helpers

    private func writeToPasteboard(_ text: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    private func flashActionFeedback(_ feedback: LogsActionFeedback) {
        actionFeedbackTask?.cancel()
        actionFeedback = feedback
        actionFeedbackTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(1200))
            } catch {
                return
            }
            guard !Task.isCancelled, let self else { return }
            if self.actionFeedback == feedback {
                self.actionFeedback = .idle
            }
        }
    }

    private func flashEntryCopyFeedback(_ entryID: UInt64) {
        entryCopyFeedbackTask?.cancel()
        entryCopyFeedback = .copied(entryID)
        entryCopyFeedbackTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(1200))
            } catch {
                return
            }
            guard !Task.isCancelled, let self else { return }
            if self.entryCopyFeedback == .copied(entryID) {
                self.entryCopyFeedback = .idle
            }
        }
    }
}
