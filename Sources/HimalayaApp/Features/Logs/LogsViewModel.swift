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

    /// Display-side minimum level filter (`nil` displays all captured levels).
    public var filterLevel: AppLogLevel? = nil
    /// Display-side module category filter (`nil` displays all categories).
    public var selectedCategory: AppLogCategory? = nil
    /// Case-insensitive substring search across message, source, category, and level.
    public var searchQuery: String = ""

    @ObservationIgnored private let preferencesController: AppPreferencesController
    @ObservationIgnored private let logCenter: AppLogCenter
    @ObservationIgnored private let enableIO: Bool
    @ObservationIgnored private let observerTokenLock = OSAllocatedUnfairLock<UUID?>(initialState: nil)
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

    /// Filtered entries ordered newest-first for live operational debugging.
    public var filteredEntries: [AppLogEntry] {
        let trimmedQuery = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let minDisplayLevel = filterLevel
        let categoryFilter = selectedCategory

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

        return result
    }

    // MARK: - Actions

    public func refreshSnapshot() {
        guard enableIO else { return }
        let latest = logCenter.snapshot()
        guard latest.revision != snapshot.revision || latest.entries.count != snapshot.entries.count else {
            return
        }
        snapshot = latest
    }

    public func clearLogs() {
        if enableIO {
            logCenter.clear()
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
        }
        flashActionFeedback(.cleared)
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
                self?.refreshSnapshot()
            }
        }
        observerTokenLock.withLock { $0 = token }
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
