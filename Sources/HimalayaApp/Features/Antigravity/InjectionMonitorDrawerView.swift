import AppKit
import Darwin
import Foundation
import HimalayaCore
import HimalayaDesign
import HimalayaInfra
import QuartzCore
import SwiftUI

// MARK: - ViewModel

@MainActor
@Observable
public final class InjectionMonitorViewModel {
    public private(set) var drawerState: InjectionDrawerState = .closed
    public private(set) var receiverState: InjectionTelemetryMachine.State = .stopped
    public private(set) var stats: InjectionTelemetryStats = InjectionTelemetryStats()
    public private(set) var badgeErrorCount: UInt64 = 0
    public private(set) var evictedCount: UInt64 = 0
    public private(set) var pendingWhilePausedCount: UInt64 = 0
    public private(set) var hasEvents: Bool = false
    public private(set) var hasVisibleEntries: Bool = false
    public private(set) var filteredEntries: [InjectionTelemetryEvent] = []
    public private(set) var filterRevision: UInt64 = 0
    public private(set) var isCopyConfirmed: Bool = false
    public private(set) var isDetailCopyConfirmed: Bool = false
    public var selectedEventID: UInt64? = nil

    public var selectedCategory: InjectionTelemetryFilterCategory = .all {
        didSet {
            guard selectedCategory != oldValue else { return }
            rebuildFilteredEntries(bumpFilterRevision: true)
        }
    }

    public var searchQuery: String = "" {
        didSet {
            guard searchQuery != oldValue else { return }
            rebuildFilteredEntries(bumpFilterRevision: true)
        }
    }

    @ObservationIgnored private var rawEntries: [InjectionTelemetryEvent] = []
    @ObservationIgnored private var lastAppliedGeneration: UInt64 = 0
    @ObservationIgnored private var timestampCache: [UInt64: String] = [:]
    @ObservationIgnored private let receiver: InterposeTelemetryReceiver?
    @ObservationIgnored private let enableIO: Bool
    @ObservationIgnored private var copyFeedbackTask: Task<Void, Never>?
    @ObservationIgnored private var detailCopyFeedbackTask: Task<Void, Never>?

    public init(paths: AppSupportPaths = AppSupportPaths(), enableIO: Bool = true) {
        self.enableIO = enableIO
        if enableIO {
            let rx = InterposeTelemetryReceiver(
                socketURL: paths.interposeTelemetrySocketURL,
                tokenURL: paths.telemetryTokenURL,
                capacity: 2000
            )
            self.receiver = rx
            rx.setHandlers(
                onSnapshot: { [weak self] snapshot in
                    DispatchQueue.main.async { [weak self] in
                        MainActor.assumeIsolated {
                            self?.applySnapshot(snapshot)
                        }
                    }
                },
                onErrorCount: { [weak self] count in
                    DispatchQueue.main.async { [weak self] in
                        MainActor.assumeIsolated {
                            self?.badgeErrorCount = count
                        }
                    }
                }
            )
            rx.start()
        } else {
            self.receiver = nil
        }
    }

    public var selectedEvent: InjectionTelemetryEvent? {
        guard let selectedEventID else { return nil }
        return filteredEntries.first(where: { $0.id == selectedEventID })
            ?? rawEntries.first(where: { $0.id == selectedEventID })
    }

    public var isDrawerOpen: Bool {
        drawerState.isOpen
    }

    public var isErrorsOnlyActive: Bool {
        selectedCategory == .errors
    }

    public func openDrawer() {
        drawerState.transition(event: .open)
        receiver?.setDrawerOpen(true)
    }

    public func closeDrawer() {
        drawerState.transition(event: .close)
        receiver?.setDrawerOpen(false)
    }

    public func toggleDrawer() {
        drawerState.transition(event: .toggle)
        receiver?.setDrawerOpen(drawerState.isOpen)
    }

    public func togglePause() {
        if receiverState.isPaused {
            receiver?.resume()
        } else if receiverState.isListening {
            receiver?.pause()
        }
    }

    public func toggleErrorsOnly() {
        selectedCategory = (selectedCategory == .errors) ? .all : .errors
    }

    public func retryReceiver() {
        receiver?.retry()
    }

    public func clearEvents() {
        selectedEventID = nil
        timestampCache.removeAll(keepingCapacity: true)
        if let receiver {
            receiver.clear()
        } else {
            rawEntries = []
            filteredEntries = []
            stats = InjectionTelemetryStats()
            badgeErrorCount = 0
            evictedCount = 0
            pendingWhilePausedCount = 0
            hasEvents = false
            hasVisibleEntries = false
            filterRevision &+= 1
        }
    }

    public func stop() {
        receiver?.stop()
    }

    public func stopSync() {
        receiver?.stopSync()
    }

    public func suspendTelemetryForPurge() -> Bool {
        receiver?.suspendForExternalPurgeSync() ?? false
    }

    public func resumeTelemetryAfterPurge(wasPaused: Bool) {
        receiver?.resumeAfterExternalPurge(wasPaused: wasPaused)
    }

    public func selectEvent(_ event: InjectionTelemetryEvent?) {
        if selectedEventID == event?.id {
            selectedEventID = nil
        } else {
            selectedEventID = event?.id
        }
    }

    /// Cached zero-DateFormatter timestamp (`HH:mm:ss.SSS`) keyed by monotonic event ID.
    public func formattedTimestamp(for event: InjectionTelemetryEvent) -> String {
        if let cached = timestampCache[event.id] {
            return cached
        }
        let comps = Calendar.current.dateComponents([.hour, .minute, .second, .nanosecond], from: event.timestamp)
        let h = comps.hour ?? 0
        let m = comps.minute ?? 0
        let s = comps.second ?? 0
        let ms = (comps.nanosecond ?? 0) / 1_000_000
        let formatted = String(format: "%02d:%02d:%02d.%03d", h, m, s, ms)
        if timestampCache.count > 2500 {
            timestampCache.removeAll(keepingCapacity: true)
        }
        timestampCache[event.id] = formatted
        return formatted
    }

    /// Formats error codes strictly within the event's namespace (`netdb` `EAI_*` for DNS vs POSIX `errno`).
    public func formattedErrorCode(for event: InjectionTelemetryEvent) -> String? {
        guard event.errNo != 0 else { return nil }
        if event.kind.isDNS {
            let name: String = switch event.errNo {
            case EAI_AGAIN: "EAI_AGAIN"
            case EAI_NONAME: "EAI_NONAME"
            case EAI_FAIL: "EAI_FAIL"
            case EAI_FAMILY: "EAI_FAMILY"
            case EAI_MEMORY: "EAI_MEMORY"
            case EAI_NODATA: "EAI_NODATA"
            default: "EAI \(event.errNo)"
            }
            return "\(name) (\(event.errNo))"
        }
        let name: String = switch event.errNo {
        case ECONNREFUSED: "ECONNREFUSED"
        case ETIMEDOUT: "ETIMEDOUT"
        case EACCES: "EACCES"
        case EPERM: "EPERM"
        case ENOENT: "ENOENT"
        case EHOSTUNREACH: "EHOSTUNREACH"
        case ENETUNREACH: "ENETUNREACH"
        case ECONNRESET: "ECONNRESET"
        case EPIPE: "EPIPE"
        case ENOBUFS: "ENOBUFS"
        default: "errno \(event.errNo)"
        }
        return "\(name) (\(event.errNo))"
    }

    public func copyVisibleEvents(l10n: L10n) {
        guard !filteredEntries.isEmpty else { return }
        let lines = filteredEntries.map { formatEventLine($0, l10n: l10n) }.joined(separator: "\n")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(lines, forType: .string)
        flashCopyConfirmation(detail: false)
    }

    public func copySingleEvent(_ event: InjectionTelemetryEvent, l10n: L10n) {
        let text = formatEventLine(event, l10n: l10n)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        flashCopyConfirmation(detail: true)
    }

    public func applySnapshotForTesting(_ snapshot: InterposeTelemetrySnapshot) {
        applySnapshot(snapshot)
    }

    // MARK: - Private

    private func applySnapshot(_ snapshot: InterposeTelemetrySnapshot) {
        if snapshot.generation != 0 && snapshot.generation < lastAppliedGeneration {
            return
        }
        if snapshot.generation != 0 {
            lastAppliedGeneration = snapshot.generation
        }
        if receiverState != snapshot.receiverState {
            receiverState = snapshot.receiverState
        }
        if stats != snapshot.stats {
            stats = snapshot.stats
        }
        if badgeErrorCount != snapshot.stats.errorCount {
            badgeErrorCount = snapshot.stats.errorCount
        }
        if evictedCount != snapshot.evictedCount {
            evictedCount = snapshot.evictedCount
        }
        if pendingWhilePausedCount != snapshot.pendingWhilePausedCount {
            pendingWhilePausedCount = snapshot.pendingWhilePausedCount
        }
        let nextHasEvents = snapshot.stats.totalEvents > 0 || !snapshot.entries.isEmpty
        if hasEvents != nextHasEvents {
            hasEvents = nextHasEvents
        }
        rawEntries = snapshot.entries
        rebuildFilteredEntries(bumpFilterRevision: false)
    }

    private func rebuildFilteredEntries(bumpFilterRevision: Bool) {
        let trimmedQuery = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let nextEntries: [InjectionTelemetryEvent]
        if selectedCategory == .all && trimmedQuery.isEmpty {
            nextEntries = rawEntries
        } else {
            nextEntries = rawEntries.filter {
                $0.matches(category: selectedCategory, trimmedQuery: trimmedQuery)
            }
        }

        let changed = nextEntries.count != filteredEntries.count
            || nextEntries.first?.id != filteredEntries.first?.id
            || nextEntries.last?.id != filteredEntries.last?.id
            || bumpFilterRevision

        if changed {
            filteredEntries = nextEntries
            let nextHasVisible = !nextEntries.isEmpty
            if hasVisibleEntries != nextHasVisible {
                hasVisibleEntries = nextHasVisible
            }
        }
        if let selID = selectedEventID, !filteredEntries.contains(where: { $0.id == selID }) {
            selectedEventID = nil
        }
        if bumpFilterRevision {
            filterRevision &+= 1
        }
    }

    private func formatEventLine(_ event: InjectionTelemetryEvent, l10n: L10n) -> String {
        let ts = formattedTimestamp(for: event)
        var parts = [
            "[\(ts)]",
            "[\(event.kind.shortTag)]",
            "\(event.processName)(\(event.pid))",
            event.syscallLabel,
            event.displayTarget
        ]
        if let fake = event.formattedFakeIP {
            parts.append("fakeip=\(fake)")
        }
        if event.latencyMs > 0 {
            parts.append("\(event.latencyMs)ms")
        }
        if let err = formattedErrorCode(for: event) {
            parts.append(err)
        }
        parts.append("— \(l10n.injectionDiagnosisSummary(event.diagnosisKey))")
        return parts.joined(separator: " ")
    }

    private func flashCopyConfirmation(detail: Bool) {
        if detail {
            detailCopyFeedbackTask?.cancel()
            isDetailCopyConfirmed = true
            detailCopyFeedbackTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(1200))
                guard !Task.isCancelled, let self else { return }
                self.isDetailCopyConfirmed = false
            }
        } else {
            copyFeedbackTask?.cancel()
            isCopyConfirmed = true
            copyFeedbackTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(1200))
                guard !Task.isCancelled, let self else { return }
                self.isCopyConfirmed = false
            }
        }
    }
}

// MARK: - Hero Monitor Button (34pt Visual / 44pt Hit Target + Optional 6pt Error Dot)

struct InjectionMonitorTriggerButton: View {
    let errorCount: UInt64
    let isActive: Bool
    let helpText: String
    let action: @MainActor () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.himalayaTheme) private var theme
    @State private var isHovered = false

    var body: some View {
        let isDark = colorScheme == .dark
        let shape = RoundedRectangle(cornerRadius: HimalayaRadius.control, style: .continuous)
        let bgColor: Color = if isActive {
            theme.accent.opacity(isDark ? 0.16 : 0.10)
        } else if isHovered {
            HimalayaColor.hoverNeutral(isDark)
        } else {
            HimalayaColor.controlSurface(isDark)
        }
        let borderColor: Color = isActive ? theme.accent.opacity(0.45) : HimalayaColor.borderControl(isDark)
        let iconColor: Color = isActive ? theme.accent : HimalayaColor.textSecondary(isDark)

        Button(action: action) {
            ZStack(alignment: .topTrailing) {
                HimalayaIcon("waveform.path.ecg", size: 13.5)
                    .foregroundStyle(iconColor)
                    .frame(width: 34, height: HimalayaControlHeight.standard)

                if errorCount > 0 {
                    Circle()
                        .fill(HimalayaColor.statusRed(isDark))
                        .frame(width: 6, height: 6)
                        .offset(x: -5, y: 5)
                }
            }
            .frame(width: 34, height: HimalayaControlHeight.standard)
            .background(bgColor, in: shape)
            .overlay(shape.strokeBorder(borderColor, lineWidth: 1))
            .frame(minWidth: HimalayaHitTarget.minimum, minHeight: HimalayaHitTarget.minimum)
            .contentShape(Rectangle())
        }
        .buttonStyle(HimalayaPressButtonStyle())
        .focusEffectDisabled()
        .accessibilityLabel(helpText)
        .onHover { isHovered = $0 }
        .help(helpText)
    }
}

// MARK: - Trailing Inset Floating Drawer Overlay

struct InjectionMonitorDrawerOverlayView: View {
    let viewModel: InjectionMonitorViewModel
    let l10n: L10n

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let isDark = colorScheme == .dark

        GeometryReader { proxy in
            let maxAllowed = max(280, proxy.size.width - 24)
            let drawerWidth = min(520, maxAllowed)

            ZStack(alignment: .trailing) {
                Color.black
                    .opacity(isDark ? 0.36 : 0.16)
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture {
                        viewModel.closeDrawer()
                    }

                InjectionMonitorDrawerPanel(viewModel: viewModel, l10n: l10n)
                    .frame(width: drawerWidth)
                    .frame(maxHeight: .infinity)
                    .padding(.top, 10)
                    .padding(.trailing, 12)
                    .padding(.bottom, 12)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

// MARK: - Drawer Panel (Narrow @Observable-Isolated Subviews for Zero-Flicker Live Updates)

private struct InjectionFilterOption: Identifiable, Sendable, Equatable {
    let id: String
    let category: InjectionTelemetryFilterCategory
    let title: String

    nonisolated static func allOptions(l10n: L10n) -> [InjectionFilterOption] {
        InjectionTelemetryFilterCategory.allCases.map {
            InjectionFilterOption(id: $0.rawValue, category: $0, title: l10n.injectionFilterLabel($0))
        }
    }
}

private struct InjectionFilterMenuItemButton: View {
    let option: InjectionFilterOption
    let onSelect: @MainActor @Sendable (InjectionTelemetryFilterCategory) -> Void

    nonisolated init(
        option: InjectionFilterOption,
        onSelect: @escaping @MainActor @Sendable (InjectionTelemetryFilterCategory) -> Void
    ) {
        self.option = option
        self.onSelect = onSelect
    }

    var body: some View {
        Button(option.title) {
            onSelect(option.category)
        }
    }
}

private struct InjectionErrorsOnlyButton: View {
    let title: String
    let isActive: Bool
    let hasErrors: Bool
    let action: @MainActor () -> Void

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let isDark = colorScheme == .dark
        let shape = RoundedRectangle(cornerRadius: HimalayaRadius.control, style: .continuous)
        let red = HimalayaColor.statusRed(isDark)

        Button(action: action) {
            HStack(spacing: 4) {
                Circle()
                    .fill(isActive || hasErrors ? red : HimalayaColor.textTertiary(isDark))
                    .frame(width: 6, height: 6)
                Text(title)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(isActive ? red : HimalayaColor.textSecondary(isDark))
                    .lineLimit(1)
            }
            .padding(.horizontal, 10)
            .frame(height: HimalayaControlHeight.standard)
            .background(
                isActive ? red.opacity(isDark ? 0.16 : 0.10) : HimalayaColor.controlSurface(isDark),
                in: shape
            )
            .overlay(
                shape.strokeBorder(
                    isActive ? red.opacity(0.45) : HimalayaColor.borderControl(isDark),
                    lineWidth: 1
                )
            )
            .frame(minHeight: HimalayaHitTarget.minimum)
            .contentShape(Rectangle())
        }
        .buttonStyle(HimalayaPressButtonStyle())
        .focusEffectDisabled()
    }
}

/// Root shell of the drawer. Intentionally reads ZERO high-frequency properties (`stats`, `filteredEntries`, `selectedEventID`)
/// so live 12.5 Hz telemetry ticks NEVER re-evaluate the panel chrome, filter bar, or search field.
private struct InjectionMonitorDrawerPanel: View {
    let viewModel: InjectionMonitorViewModel
    let l10n: L10n

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let isDark = colorScheme == .dark
        let panelShape = RoundedRectangle(cornerRadius: HimalayaRadius.cardOuter, style: .continuous)

        VStack(alignment: .leading, spacing: 0) {
            InjectionDrawerHeaderSection(viewModel: viewModel, l10n: l10n)
            InjectionDrawerMetricStripSection(viewModel: viewModel, l10n: l10n)
            InjectionDrawerFilterBarSection(viewModel: viewModel, l10n: l10n)

            Rectangle()
                .fill(HimalayaColor.borderSubtle(isDark))
                .frame(height: 1)

            InjectionDrawerStreamSection(viewModel: viewModel, l10n: l10n)
            InjectionDrawerDetailFooterSection(viewModel: viewModel, l10n: l10n)
        }
        .background(HimalayaColor.cardSurface(isDark), in: panelShape)
        .overlay(panelShape.strokeBorder(HimalayaColor.borderControl(isDark), lineWidth: 1))
        .shadow(
            color: Color.black.opacity(isDark ? 0.45 : 0.16),
            radius: 24,
            x: -4,
            y: 8
        )
    }
}

private struct InjectionDrawerHeaderSection: View {
    let viewModel: InjectionMonitorViewModel
    let l10n: L10n

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.himalayaTheme) private var theme

    var body: some View {
        let isDark = colorScheme == .dark

        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                HimalayaIcon("waveform.path.ecg", size: 14)
                    .foregroundStyle(theme.accent)

                Text(l10n.injectionMonitorTitle)
                    .font(.system(size: 14.5, weight: .bold))
                    .foregroundStyle(HimalayaColor.textPrimary(isDark))
                    .lineLimit(1)

                receiverStateBadge(isDark: isDark)

                Spacer(minLength: 6)

                if viewModel.receiverState.isListening || viewModel.receiverState.isPaused {
                    HimalayaIconButton(
                        systemImage: viewModel.receiverState.isPaused ? "play.fill" : "pause.fill",
                        helpText: viewModel.receiverState.isPaused ? l10n.injectionResume : l10n.injectionPause
                    ) {
                        viewModel.togglePause()
                    }
                } else if viewModel.receiverState.failureReason != nil {
                    HimalayaSecondaryButton(l10n.injectionRetry, systemImage: "arrow.clockwise") {
                        viewModel.retryReceiver()
                    }
                }

                HimalayaIconButton(
                    systemImage: "doc.on.doc",
                    helpText: l10n.logsCopy,
                    isConfirmed: viewModel.isCopyConfirmed
                ) {
                    viewModel.copyVisibleEvents(l10n: l10n)
                }
                .disabled(!viewModel.hasVisibleEntries)
                .opacity(viewModel.hasVisibleEntries ? 1 : 0.45)

                HimalayaIconButton(
                    systemImage: "trash",
                    helpText: l10n.injectionClear
                ) {
                    viewModel.clearEvents()
                }
                .disabled(!viewModel.hasEvents)
                .opacity(viewModel.hasEvents ? 1 : 0.45)

                HimalayaIconButton(
                    systemImage: "xmark",
                    helpText: l10n.close
                ) {
                    viewModel.closeDrawer()
                }
                .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 14)
            .padding(.top, 10)
            .padding(.bottom, 6)

            if let reason = viewModel.receiverState.failureReason {
                HStack(spacing: 8) {
                    HimalayaIcon("exclamationmark.triangle.fill", size: 12)
                        .foregroundStyle(HimalayaColor.statusRed(isDark))
                    Text(l10n.injectionReceiverFailureMessage(reason))
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(HimalayaColor.statusRed(isDark))
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 14)
                .padding(.bottom, 8)
            }
        }
    }

    @ViewBuilder
    private func receiverStateBadge(isDark: Bool) -> some View {
        let pillShape = Capsule(style: .circular)
        let (dotColor, title): (Color, String) = switch viewModel.receiverState {
        case .listening, .binding:
            (HimalayaColor.statusGreen(isDark), l10n.injectionStateLive)
        case .paused:
            (HimalayaColor.statusAmber(isDark), l10n.injectionStatePaused)
        case .stopped:
            (HimalayaColor.textTertiary(isDark), l10n.injectionStateStopped)
        case .failed:
            (HimalayaColor.statusRed(isDark), l10n.injectionStateFailed)
        }

        HStack(spacing: 5) {
            Circle()
                .fill(dotColor)
                .frame(width: 6, height: 6)
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(HimalayaColor.textSecondary(isDark))
                .lineLimit(1)
        }
        .padding(.horizontal, 8)
        .frame(height: HimalayaControlHeight.badge)
        .background(HimalayaColor.segmentedTrack(isDark), in: pillShape)
        .overlay(pillShape.strokeBorder(HimalayaColor.borderSubtle(isDark), lineWidth: 1))
    }
}

private struct InjectionDrawerMetricStripSection: View {
    let viewModel: InjectionMonitorViewModel
    let l10n: L10n

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let isDark = colorScheme == .dark
        let stats = viewModel.stats

        HStack(spacing: 12) {
            metricItem(
                label: l10n.injectionMetricProxied,
                value: stats.proxiedCount,
                tint: HimalayaColor.statusGreen(isDark),
                isDark: isDark
            )
            metricItem(
                label: l10n.injectionMetricUdpBlocked,
                value: stats.udpBlockedCount,
                tint: HimalayaColor.statusAmber(isDark),
                isDark: isDark
            )
            metricItem(
                label: l10n.injectionMetricErrors,
                value: stats.errorCount,
                tint: stats.errorCount > 0
                    ? HimalayaColor.statusRed(isDark)
                    : HimalayaColor.textTertiary(isDark),
                isDark: isDark
            )
            metricItem(
                label: l10n.injectionMetricStripped,
                value: stats.execStrippedCount,
                tint: HimalayaColor.textSecondary(isDark),
                isDark: isDark
            )

            Spacer(minLength: 4)

            if viewModel.pendingWhilePausedCount > 0 {
                Text(verbatim: l10n.injectionPendingPaused(viewModel.pendingWhilePausedCount))
                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(HimalayaColor.statusAmber(isDark))
                    .lineLimit(1)
            } else if stats.suppressedCount > 0 {
                Text(verbatim: l10n.injectionSuppressed(stats.suppressedCount))
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(HimalayaColor.textTertiary(isDark))
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 14)
        .padding(.bottom, 8)
    }

    private func metricItem(label: String, value: UInt64, tint: Color, isDark: Bool) -> some View {
        HStack(spacing: 4) {
            Circle()
                .fill(tint)
                .frame(width: 5, height: 5)
            Text(label)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(HimalayaColor.textTertiary(isDark))
                .lineLimit(1)
            Text(verbatim: "\(value)")
                .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(HimalayaColor.textPrimary(isDark))
                .lineLimit(1)
        }
    }
}

private struct InjectionDrawerFilterBarSection: View {
    @Bindable var viewModel: InjectionMonitorViewModel
    let l10n: L10n

    var body: some View {
        let filterOptions = InjectionFilterOption.allOptions(l10n: l10n)
        let onSelectFilter: @MainActor @Sendable (InjectionTelemetryFilterCategory) -> Void = { category in
            viewModel.selectedCategory = category
        }

        HStack(spacing: 8) {
            HimalayaMenuButton(l10n.injectionFilterLabel(viewModel.selectedCategory)) {
                ForEach(filterOptions) { @Sendable option in
                    InjectionFilterMenuItemButton(option: option, onSelect: onSelectFilter)
                }
            }
            .frame(width: 132)

            TextField(l10n.injectionSearchPlaceholder, text: $viewModel.searchQuery)
                .autocorrectionDisabled(true)
                .himalayaInputChrome()

            InjectionErrorsOnlyButton(
                title: l10n.injectionOnlyErrors,
                isActive: viewModel.isErrorsOnlyActive,
                hasErrors: viewModel.badgeErrorCount > 0
            ) {
                viewModel.toggleErrorsOnly()
            }
        }
        .padding(.horizontal, 14)
        .padding(.bottom, 8)
    }
}

private struct InjectionDrawerStreamSection: View {
    let viewModel: InjectionMonitorViewModel
    let l10n: L10n

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let isDark = colorScheme == .dark
        let entries = viewModel.filteredEntries

        ZStack {
            if entries.isEmpty {
                VStack(spacing: 8) {
                    HimalayaIcon("waveform.path.ecg", size: 22)
                        .foregroundStyle(HimalayaColor.textTertiary(isDark).opacity(0.75))

                    Text(viewModel.hasEvents ? l10n.injectionNoMatchingEvents : l10n.injectionEmptyTitle)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(HimalayaColor.textSecondary(isDark))

                    if !viewModel.hasEvents {
                        Text(l10n.injectionEmptyHint)
                            .font(.system(size: 11.5))
                            .foregroundStyle(HimalayaColor.textTertiary(isDark))
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: 320)
                    }
                }
                .padding(24)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                InterposeEventTableView(
                    entries: entries,
                    filterRevision: viewModel.filterRevision,
                    selectedEventID: viewModel.selectedEventID,
                    isDark: isDark,
                    formattedTimeFor: { event in viewModel.formattedTimestamp(for: event) },
                    onSelectEvent: { event in viewModel.selectEvent(event) },
                    onCopyEvent: { event in viewModel.copySingleEvent(event, l10n: l10n) }
                )
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct InjectionDrawerDetailFooterSection: View {
    let viewModel: InjectionMonitorViewModel
    let l10n: L10n

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        if let event = viewModel.selectedEvent {
            let isDark = colorScheme == .dark
            VStack(alignment: .leading, spacing: 0) {
                Rectangle()
                    .fill(HimalayaColor.borderSubtle(isDark))
                    .frame(height: 1)

                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        Text(verbatim: "\(event.syscallLabel) · \(event.processName) (PID \(event.pid))")
                            .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(HimalayaColor.textPrimary(isDark))
                            .lineLimit(1)
                            .truncationMode(.tail)

                        Spacer(minLength: 6)

                        if let errText = viewModel.formattedErrorCode(for: event) {
                            Text(verbatim: errText)
                                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                .foregroundStyle(HimalayaColor.statusRed(isDark))
                                .lineLimit(1)
                        } else if event.latencyMs > 0 {
                            Text(verbatim: "\(event.latencyMs) ms")
                                .font(.system(size: 11, weight: .medium, design: .monospaced))
                                .monospacedDigit()
                                .foregroundStyle(HimalayaColor.textSecondary(isDark))
                                .lineLimit(1)
                        }

                        HimalayaIconButton(
                            systemImage: "doc.on.doc",
                            helpText: l10n.logsCopy,
                            isConfirmed: viewModel.isDetailCopyConfirmed
                        ) {
                            viewModel.copySingleEvent(event, l10n: l10n)
                        }
                    }

                    if let fake = event.formattedFakeIP {
                        Text(verbatim: "\(fake) -> \(event.displayTarget)")
                            .font(.system(size: 11, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(HimalayaColor.textSecondary(isDark))
                            .lineLimit(1)
                            .truncationMode(.middle)
                    } else if !event.detail.isEmpty {
                        Text(verbatim: event.detail)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(HimalayaColor.textSecondary(isDark))
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }

                    Text(l10n.injectionDiagnosisSummary(event.diagnosisKey))
                        .font(.system(size: 11.5, weight: event.isError ? .medium : .regular))
                        .foregroundStyle(
                            event.isError
                                ? HimalayaColor.statusRed(isDark)
                                : HimalayaColor.textSecondary(isDark)
                        )
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(HimalayaColor.canvas(isDark).opacity(0.65))
            }
        }
    }
}

// MARK: - Virtualized Fixed-Row-Height NSTableView (Zero-Flicker Incremental Updates + AppKit Copy Chain)

private struct InterposeEventTableView: NSViewRepresentable {
    let entries: [InjectionTelemetryEvent]
    let filterRevision: UInt64
    let selectedEventID: UInt64?
    let isDark: Bool
    let formattedTimeFor: @MainActor (InjectionTelemetryEvent) -> String
    let onSelectEvent: @MainActor (InjectionTelemetryEvent?) -> Void
    let onCopyEvent: @MainActor (InjectionTelemetryEvent) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(
            entries: entries,
            filterRevision: filterRevision,
            selectedEventID: selectedEventID,
            isDark: isDark,
            formattedTimeFor: formattedTimeFor,
            onSelectEvent: onSelectEvent,
            onCopyEvent: onCopyEvent
        )
    }

    func makeNSView(context: Context) -> InterposeStreamScrollView {
        let scrollView = InterposeStreamScrollView(frame: NSRect(x: 0, y: 0, width: 460, height: 320))
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = false
        scrollView.backgroundColor = .clear
        scrollView.contentView.drawsBackground = false
        scrollView.appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
        HimalayaOverlayScroller.enforce(on: scrollView, hidden: false)

        let tableView = InterposeStreamNSTableView(frame: scrollView.bounds)
        tableView.style = .plain
        tableView.headerView = nil
        tableView.backgroundColor = .clear
        tableView.selectionHighlightStyle = .none
        tableView.intercellSpacing = .zero
        tableView.usesAutomaticRowHeights = false
        tableView.rowHeight = 34
        tableView.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        tableView.allowsMultipleSelection = false
        tableView.allowsEmptySelection = true
        tableView.allowsColumnReordering = false
        tableView.allowsColumnResizing = false
        tableView.allowsColumnSelection = false
        tableView.usesAlternatingRowBackgroundColors = false
        tableView.gridStyleMask = []
        tableView.focusRingType = .none

        let column = NSTableColumn(identifier: .interposeEventColumn)
        column.resizingMask = .autoresizingMask
        column.isEditable = false
        column.minWidth = 120
        column.width = max(120, scrollView.contentSize.width)
        tableView.addTableColumn(column)

        let coordinator = context.coordinator
        tableView.dataSource = coordinator
        tableView.delegate = coordinator
        tableView.target = coordinator
        tableView.action = #selector(Coordinator.handleRowClick(_:))
        tableView.hasCopyableSelection = { [weak coordinator] in
            coordinator?.hasCopyableSelection ?? false
        }
        tableView.onCopySelectedRow = { [weak coordinator] in
            coordinator?.copySelectedRow()
        }

        scrollView.documentView = tableView
        coordinator.attach(scrollView: scrollView, tableView: tableView)
        tableView.reloadData()
        scrollView.syncColumnWidthIfNeeded()
        return scrollView
    }

    func updateNSView(_ scrollView: InterposeStreamScrollView, context: Context) {
        context.coordinator.update(
            entries: entries,
            filterRevision: filterRevision,
            selectedEventID: selectedEventID,
            isDark: isDark,
            formattedTimeFor: formattedTimeFor,
            onSelectEvent: onSelectEvent,
            onCopyEvent: onCopyEvent,
            scrollView: scrollView
        )
    }

    @MainActor
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        private static let maxIncrementalInsertDelta = 64

        private var entries: [InjectionTelemetryEvent]
        private var entryIndexByID: [UInt64: Int]
        private var lastFilterRevision: UInt64
        private var selectedEventID: UInt64?
        private var lastIsDark: Bool
        private var formattedTimeFor: @MainActor (InjectionTelemetryEvent) -> String
        private var onSelectEvent: @MainActor (InjectionTelemetryEvent?) -> Void
        private var onCopyEvent: @MainActor (InjectionTelemetryEvent) -> Void

        private weak var scrollView: InterposeStreamScrollView?
        private weak var tableView: InterposeStreamNSTableView?
        private var isObservingScrollerStyle = false

        var hasCopyableSelection: Bool {
            guard let selectedEventID else { return false }
            return entryIndexByID[selectedEventID] != nil
        }

        init(
            entries: [InjectionTelemetryEvent],
            filterRevision: UInt64,
            selectedEventID: UInt64?,
            isDark: Bool,
            formattedTimeFor: @escaping @MainActor (InjectionTelemetryEvent) -> String,
            onSelectEvent: @escaping @MainActor (InjectionTelemetryEvent?) -> Void,
            onCopyEvent: @escaping @MainActor (InjectionTelemetryEvent) -> Void
        ) {
            self.entries = entries
            self.entryIndexByID = Self.buildIndexMap(entries)
            self.lastFilterRevision = filterRevision
            self.selectedEventID = selectedEventID
            self.lastIsDark = isDark
            self.formattedTimeFor = formattedTimeFor
            self.onSelectEvent = onSelectEvent
            self.onCopyEvent = onCopyEvent
            super.init()
        }

        deinit {
            NotificationCenter.default.removeObserver(self)
        }

        private static func buildIndexMap(_ list: [InjectionTelemetryEvent]) -> [UInt64: Int] {
            var map: [UInt64: Int] = [:]
            map.reserveCapacity(list.count)
            for (idx, item) in list.enumerated() {
                map[item.id] = idx
            }
            return map
        }

        func attach(scrollView: InterposeStreamScrollView, tableView: InterposeStreamNSTableView) {
            self.scrollView = scrollView
            self.tableView = tableView
            guard !isObservingScrollerStyle else { return }
            isObservingScrollerStyle = true
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(handlePreferredScrollerStyleChanged(_:)),
                name: NSScroller.preferredScrollerStyleDidChangeNotification,
                object: nil
            )
        }

        @objc private nonisolated func handlePreferredScrollerStyleChanged(_ notification: Notification) {
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let scrollView = self?.scrollView else { return }
                    HimalayaOverlayScroller.enforce(on: scrollView, hidden: false)
                }
            }
        }

        func update(
            entries newEntries: [InjectionTelemetryEvent],
            filterRevision: UInt64,
            selectedEventID newSelectedID: UInt64?,
            isDark: Bool,
            formattedTimeFor: @escaping @MainActor (InjectionTelemetryEvent) -> String,
            onSelectEvent: @escaping @MainActor (InjectionTelemetryEvent?) -> Void,
            onCopyEvent: @escaping @MainActor (InjectionTelemetryEvent) -> Void,
            scrollView: InterposeStreamScrollView
        ) {
            self.formattedTimeFor = formattedTimeFor
            self.onSelectEvent = onSelectEvent
            self.onCopyEvent = onCopyEvent

            let themeChanged = (isDark != lastIsDark)
            let filterChanged = (filterRevision != lastFilterRevision)
            let previousSelectedID = selectedEventID
            let selectionChanged = (newSelectedID != previousSelectedID)
            let prevEntries = entries
            let dataChanged = filterChanged
                || newEntries.count != prevEntries.count
                || newEntries.first?.id != prevEntries.first?.id
                || newEntries.last?.id != prevEntries.last?.id

            if themeChanged {
                lastIsDark = isDark
                scrollView.appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
                HimalayaOverlayScroller.enforce(on: scrollView, hidden: false)
            }

            selectedEventID = newSelectedID
            lastFilterRevision = filterRevision

            guard let tableView else {
                entries = newEntries
                entryIndexByID = Self.buildIndexMap(newEntries)
                return
            }

            // Fast zero-flicker path: ONLY row selection changed -> repaint strictly the 1-2 affected cells in-place
            if !dataChanged && !themeChanged {
                if selectionChanged {
                    repaintRow(forID: previousSelectedID, in: tableView)
                    repaintRow(forID: newSelectedID, in: tableView)
                }
                return
            }

            // Compute incremental head-prepend / tail-eviction delta to avoid full reloadData() flicker
            if !filterChanged && !themeChanged,
               let delta = computeIncrementalHeadDelta(old: prevEntries, new: newEntries) {
                let prevOriginY = scrollView.contentView.bounds.origin.y
                let wasScrolledDown = prevOriginY > 1.0

                entries = newEntries
                entryIndexByID = Self.buildIndexMap(newEntries)

                CATransaction.begin()
                CATransaction.setDisableActions(true)
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0
                    ctx.allowsImplicitAnimation = false
                    tableView.beginUpdates()
                    if delta.removedTail > 0 {
                        let tailStart = prevEntries.count - delta.removedTail
                        tableView.removeRows(
                            at: IndexSet(integersIn: tailStart..<prevEntries.count),
                            withAnimation: []
                        )
                    }
                    if delta.insertedHead > 0 {
                        tableView.insertRows(
                            at: IndexSet(integersIn: 0..<delta.insertedHead),
                            withAnimation: []
                        )
                    }
                    tableView.endUpdates()
                }
                if wasScrolledDown && delta.insertedHead > 0 {
                    let exactContentHeight = CGFloat(newEntries.count) * tableView.rowHeight
                    let maxY = max(0, exactContentHeight - scrollView.contentView.bounds.height)
                    let compensatedY = prevOriginY + CGFloat(delta.insertedHead) * tableView.rowHeight
                    scrollView.contentView.scroll(to: NSPoint(x: 0, y: min(compensatedY, maxY)))
                    scrollView.reflectScrolledClipView(scrollView.contentView)
                }
                if selectionChanged {
                    repaintRow(forID: previousSelectedID, in: tableView)
                    repaintRow(forID: newSelectedID, in: tableView)
                }
                CATransaction.commit()
                return
            }

            // Fallback full reload (only on filter/theme change or >64-row burst jump)
            let prevOriginY = scrollView.contentView.bounds.origin.y
            let prevFirstID = prevEntries.first?.id
            entries = newEntries
            entryIndexByID = Self.buildIndexMap(newEntries)

            CATransaction.begin()
            CATransaction.setDisableActions(true)
            tableView.reloadData()
            if filterChanged {
                scrollView.contentView.scroll(to: .zero)
                scrollView.reflectScrolledClipView(scrollView.contentView)
            } else if prevOriginY > 1.0,
                      let prevFirstID,
                      let shiftedIdx = entryIndexByID[prevFirstID],
                      shiftedIdx > 0 {
                let exactContentHeight = CGFloat(newEntries.count) * tableView.rowHeight
                let maxY = max(0, exactContentHeight - scrollView.contentView.bounds.height)
                let compensatedY = prevOriginY + CGFloat(shiftedIdx) * tableView.rowHeight
                scrollView.contentView.scroll(to: NSPoint(x: 0, y: min(compensatedY, maxY)))
                scrollView.reflectScrolledClipView(scrollView.contentView)
            }
            CATransaction.commit()
        }

        private func computeIncrementalHeadDelta(
            old: [InjectionTelemetryEvent],
            new: [InjectionTelemetryEvent]
        ) -> (insertedHead: Int, removedTail: Int)? {
            guard !old.isEmpty, !new.isEmpty else { return nil }
            let oldFirstID = old[0].id
            var insertedHead = 0
            while insertedHead < new.count && insertedHead <= Self.maxIncrementalInsertDelta {
                if new[insertedHead].id == oldFirstID {
                    break
                }
                insertedHead += 1
            }
            guard insertedHead <= Self.maxIncrementalInsertDelta,
                  insertedHead < new.count,
                  new[insertedHead].id == oldFirstID
            else {
                return nil
            }
            let remainingFromOld = new.count - insertedHead
            guard remainingFromOld <= old.count else { return nil }
            // Verify tail alignment so we never apply a mismatched diff
            if remainingFromOld > 0 && new[new.count - 1].id != old[remainingFromOld - 1].id {
                return nil
            }
            let removedTail = old.count - remainingFromOld
            guard insertedHead > 0 || removedTail > 0 else { return nil }
            return (insertedHead, removedTail)
        }

        private func repaintRow(forID id: UInt64?, in tableView: NSTableView) {
            guard let id, let row = entryIndexByID[id], row >= 0, row < entries.count else { return }
            guard let cell = tableView.view(atColumn: 0, row: row, makeIfNecessary: false) as? InterposeEventCellView else {
                return
            }
            let entry = entries[row]
            cell.configure(
                entry: entry,
                timeText: formattedTimeFor(entry),
                isSelected: entry.id == selectedEventID,
                isDark: lastIsDark
            )
        }

        func numberOfRows(in tableView: NSTableView) -> Int {
            entries.count
        }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            guard row >= 0, row < entries.count else { return nil }
            let entry = entries[row]
            let cell = (tableView.makeView(withIdentifier: .interposeEventCell, owner: nil) as? InterposeEventCellView)
                ?? InterposeEventCellView(identifier: .interposeEventCell)
            cell.configure(
                entry: entry,
                timeText: formattedTimeFor(entry),
                isSelected: entry.id == selectedEventID,
                isDark: lastIsDark
            )
            return cell
        }

        @objc func handleRowClick(_ sender: NSTableView) {
            let row = sender.clickedRow
            guard row >= 0, row < entries.count else {
                onSelectEvent(nil)
                return
            }
            onSelectEvent(entries[row])
        }

        func copySelectedRow() {
            guard let selectedEventID,
                  let idx = entryIndexByID[selectedEventID],
                  idx < entries.count
            else {
                return
            }
            onCopyEvent(entries[idx])
        }
    }
}

private extension NSUserInterfaceItemIdentifier {
    static let interposeEventColumn = NSUserInterfaceItemIdentifier("HimalayaInterposeEventColumn")
    static let interposeEventCell = NSUserInterfaceItemIdentifier("HimalayaInterposeEventCell")
}

private final class InterposeStreamScrollView: NSScrollView {
    override func layout() {
        super.layout()
        HimalayaOverlayScroller.enforce(on: self, hidden: false)
        syncColumnWidthIfNeeded()
    }

    func syncColumnWidthIfNeeded() {
        guard let tableView = documentView as? NSTableView,
              let column = tableView.tableColumns.first
        else { return }
        let targetWidth = max(120, contentSize.width)
        if abs(column.width - targetWidth) > 0.5 {
            column.width = targetWidth
        }
    }
}

private final class InterposeStreamNSTableView: NSTableView {
    var hasCopyableSelection: (@MainActor () -> Bool)?
    var onCopySelectedRow: (@MainActor () -> Void)?

    override var acceptsFirstResponder: Bool { true }

    @objc func copy(_ sender: Any?) {
        onCopySelectedRow?()
    }

    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(copy(_:)) {
            return hasCopyableSelection?() ?? false
        }
        return super.validateUserInterfaceItem(item)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
           event.charactersIgnoringModifiers?.lowercased() == "c",
           hasCopyableSelection?() == true {
            onCopySelectedRow?()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func keyDown(with event: NSEvent) {
        if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
           event.charactersIgnoringModifiers?.lowercased() == "c",
           hasCopyableSelection?() == true {
            onCopySelectedRow?()
            return
        }
        super.keyDown(with: event)
    }
}

private final class InterposeEventCellView: NSTableCellView {
    private let bgLayerView = NSView()
    private let timeLabel = NSTextField(labelWithString: "")
    private let tagPillView = NSView()
    private let tagLabel = NSTextField(labelWithString: "")
    private let targetLabel = NSTextField(labelWithString: "")
    private let procLabel = NSTextField(labelWithString: "")
    private let rightLabel = NSTextField(labelWithString: "")
    private let dividerView = NSView()

    init(identifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: NSRect(x: 0, y: 0, width: 460, height: 34))
        self.identifier = identifier
        wantsLayer = true
        setupViews()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setupViews() {
        bgLayerView.wantsLayer = true
        bgLayerView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(bgLayerView)

        dividerView.wantsLayer = true
        dividerView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(dividerView)

        timeLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .regular)
        timeLabel.lineBreakMode = .byClipping
        timeLabel.translatesAutoresizingMaskIntoConstraints = false
        timeLabel.setContentHuggingPriority(.required, for: .horizontal)
        timeLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        tagPillView.wantsLayer = true
        tagPillView.layer?.cornerRadius = 4
        tagPillView.translatesAutoresizingMaskIntoConstraints = false

        tagLabel.font = NSFont.monospacedSystemFont(ofSize: 9.5, weight: .bold)
        tagLabel.alignment = .center
        tagLabel.translatesAutoresizingMaskIntoConstraints = false
        tagPillView.addSubview(tagLabel)

        targetLabel.font = NSFont.monospacedSystemFont(ofSize: 11.5, weight: .medium)
        targetLabel.lineBreakMode = .byTruncatingMiddle
        targetLabel.translatesAutoresizingMaskIntoConstraints = false
        targetLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        procLabel.font = NSFont.systemFont(ofSize: 10.5, weight: .regular)
        procLabel.lineBreakMode = .byTruncatingTail
        procLabel.translatesAutoresizingMaskIntoConstraints = false
        procLabel.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        procLabel.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)

        rightLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .medium)
        rightLabel.alignment = .right
        rightLabel.lineBreakMode = .byClipping
        rightLabel.translatesAutoresizingMaskIntoConstraints = false
        rightLabel.setContentHuggingPriority(.required, for: .horizontal)
        rightLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        addSubview(timeLabel)
        addSubview(tagPillView)
        addSubview(targetLabel)
        addSubview(procLabel)
        addSubview(rightLabel)

        NSLayoutConstraint.activate([
            bgLayerView.leadingAnchor.constraint(equalTo: leadingAnchor),
            bgLayerView.trailingAnchor.constraint(equalTo: trailingAnchor),
            bgLayerView.topAnchor.constraint(equalTo: topAnchor),
            bgLayerView.bottomAnchor.constraint(equalTo: bottomAnchor),

            dividerView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            dividerView.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            dividerView.bottomAnchor.constraint(equalTo: bottomAnchor),
            dividerView.heightAnchor.constraint(equalToConstant: 1),

            timeLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            timeLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
            timeLabel.widthAnchor.constraint(equalToConstant: 74),

            tagPillView.leadingAnchor.constraint(equalTo: timeLabel.trailingAnchor, constant: 6),
            tagPillView.centerYAnchor.constraint(equalTo: centerYAnchor),
            tagPillView.widthAnchor.constraint(equalToConstant: 42),
            tagPillView.heightAnchor.constraint(equalToConstant: 18),

            tagLabel.centerXAnchor.constraint(equalTo: tagPillView.centerXAnchor),
            tagLabel.centerYAnchor.constraint(equalTo: tagPillView.centerYAnchor),

            targetLabel.leadingAnchor.constraint(equalTo: tagPillView.trailingAnchor, constant: 8),
            targetLabel.centerYAnchor.constraint(equalTo: centerYAnchor),

            procLabel.leadingAnchor.constraint(greaterThanOrEqualTo: targetLabel.trailingAnchor, constant: 8),
            procLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
            procLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 86),

            rightLabel.leadingAnchor.constraint(equalTo: procLabel.trailingAnchor, constant: 8),
            rightLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            rightLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
            rightLabel.widthAnchor.constraint(greaterThanOrEqualToConstant: 46)
        ])
    }

    func configure(
        entry: InjectionTelemetryEvent,
        timeText: String,
        isSelected: Bool,
        isDark: Bool
    ) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        timeLabel.stringValue = timeText
        tagLabel.stringValue = entry.kind.shortTag
        targetLabel.stringValue = entry.displayTarget
        procLabel.stringValue = entry.processName

        let primaryText = isDark ? NSColor(white: 0.94, alpha: 1.0) : NSColor(white: 0.10, alpha: 1.0)
        let secondaryText = isDark ? NSColor(white: 0.62, alpha: 1.0) : NSColor(white: 0.44, alpha: 1.0)
        let tertiaryText = isDark ? NSColor(white: 0.48, alpha: 1.0) : NSColor(white: 0.56, alpha: 1.0)
        let hasFailure = entry.isError || (entry.errNo != 0 && entry.kind != .udpBlocked && entry.kind != .dnsBlockedV6)

        timeLabel.textColor = tertiaryText
        targetLabel.textColor = hasFailure ? NSColor.systemRed : primaryText
        procLabel.textColor = secondaryText

        let tagColor: NSColor = switch entry.kind {
        case .tcpProxy: NSColor.systemGreen
        case .tcpDirect, .dnsDirect: hasFailure ? NSColor.systemRed : NSColor.systemBlue
        case .dnsFakeIP: NSColor.systemTeal
        case .dnsBlockedV6, .udpBlocked: NSColor.systemOrange
        case .tcpError, .dnsError: NSColor.systemRed
        case .execPreserved: NSColor.systemIndigo
        case .execStripped: NSColor.systemPurple
        }

        tagLabel.textColor = tagColor

        if hasFailure {
            rightLabel.stringValue = entry.errNo != 0 ? "E\(entry.errNo)" : "ERR"
            rightLabel.textColor = NSColor.systemRed
        } else if entry.latencyMs > 0 {
            rightLabel.stringValue = "\(entry.latencyMs)ms"
            rightLabel.textColor = secondaryText
        } else if entry.kind == .udpBlocked || entry.kind == .dnsBlockedV6 {
            rightLabel.stringValue = "DENY"
            rightLabel.textColor = NSColor.systemOrange
        } else if entry.kind == .execStripped {
            rightLabel.stringValue = "CLEAN"
            rightLabel.textColor = NSColor.systemPurple
        } else {
            rightLabel.stringValue = "OK"
            rightLabel.textColor = tertiaryText
        }

        let targetAppearance = NSAppearance(named: isDark ? .darkAqua : .aqua) ?? effectiveAppearance
        targetAppearance.performAsCurrentDrawingAppearance {
            tagPillView.layer?.backgroundColor = tagColor.withAlphaComponent(isDark ? 0.18 : 0.12).cgColor
            if isSelected {
                bgLayerView.layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(isDark ? 0.16 : 0.11).cgColor
            } else if hasFailure {
                bgLayerView.layer?.backgroundColor = NSColor.systemRed.withAlphaComponent(isDark ? 0.08 : 0.05).cgColor
            } else {
                bgLayerView.layer?.backgroundColor = NSColor.clear.cgColor
            }
            dividerView.layer?.backgroundColor = (isDark ? NSColor.white.withAlphaComponent(0.06) : NSColor.black.withAlphaComponent(0.05)).cgColor
        }
    }
}
