import AppKit
import Foundation
import HimalayaCore
import HimalayaDesign
import QuartzCore
import SwiftUI

/// Compact `UInt16` bitmask representation of visible `UsageRequestColumnID`s
/// for zero-allocation O(1) column visibility checks in AppKit header/cell hot paths.
public struct UsageRequestColumnMask: OptionSet, Sendable, Equatable, Hashable {
    public var rawValue: UInt16

    public nonisolated init(rawValue: UInt16) {
        self.rawValue = rawValue
    }

    @inline(__always)
    public nonisolated static func bitIndex(for column: UsageRequestColumnID) -> Int {
        switch column {
        case .time: return 0
        case .model: return 1
        case .cost: return 2
        case .freshInput: return 3
        case .output: return 4
        case .cacheRead: return 5
        case .cacheWrite: return 6
        case .hitRate: return 7
        case .speed: return 8
        case .firstToken: return 9
        case .duration: return 10
        }
    }

    @inline(__always)
    public nonisolated static func bit(for column: UsageRequestColumnID) -> UsageRequestColumnMask {
        let index = bitIndex(for: column)
        precondition(index >= 0 && index < UInt16.bitWidth, "UsageRequestColumnID exceeds UInt16 bitmask capacity")
        return UsageRequestColumnMask(rawValue: UInt16(1) &<< index)
    }

    public nonisolated static let all = UsageRequestColumnMask(columns: UsageRequestColumnID.allCases)

    public nonisolated init<S: Sequence>(columns: S) where S.Element == UsageRequestColumnID {
        precondition(
            UsageRequestColumnID.allCases.count <= UInt16.bitWidth,
            "UsageRequestColumnID.allCases.count must be <= 16 to fit in UInt16 bitmask"
        )
        var bits: UInt16 = 0
        for column in columns {
            bits |= UInt16(1) &<< Self.bitIndex(for: column)
        }
        self.rawValue = bits
    }

    @inline(__always)
    public nonisolated func contains(_ column: UsageRequestColumnID) -> Bool {
        (rawValue & (UInt16(1) &<< Self.bitIndex(for: column))) != 0
    }

    @inline(__always)
    public nonisolated mutating func insert(_ column: UsageRequestColumnID) {
        rawValue |= UInt16(1) &<< Self.bitIndex(for: column)
    }

    @inline(__always)
    public nonisolated mutating func remove(_ column: UsageRequestColumnID) {
        rawValue &= ~(UInt16(1) &<< Self.bitIndex(for: column))
    }
}

/// Explicit layout state machine for `UsageRequestTableView` (zero loose booleans, zero horizontal scrolling).
enum UsageRequestTableLayoutMode: Equatable, Sendable {
    /// Wide workbench viewport: single-line CC Switch multi-column layout (`38pt` rows).
    case wideSingleLine
    /// Narrow viewport: lossless two-line 5-column layout (`50pt` rows) pairing related telemetry metrics.
    case compactTwoLine

    nonisolated var rowHeight: CGFloat {
        switch self {
        case .wideSingleLine: return UsageRequestTableColumns.singleLineRowHeight
        case .compactTwoLine: return UsageRequestTableColumns.twoLineRowHeight
        }
    }
}

/// Five semantic columns used in `.compactTwoLine` mode so zero metrics are lost or clipped on narrow windows.
enum UsageRequestCompactColumn: CaseIterable, Equatable, Sendable {
    case timeModel
    case speed
    case cache
    case tokens
    case cost

    var alignment: NSTextAlignment {
        switch self {
        case .timeModel: return .left
        default: return .right
        }
    }

    var sortKey: UsageRequestSortKey? {
        switch self {
        case .timeModel: return .timeDescending
        case .speed: return .estimatedSpeedDescending
        case .cache: return .cacheHitRateDescending
        case .tokens: return nil
        case .cost: return .costDescending
        }
    }

    func headerTitle(l10n: L10n) -> String {
        switch self {
        case .timeModel: return l10n.usageColTimeModel
        case .speed: return l10n.usageColSpeedShort
        case .cache: return l10n.usageColCache
        case .tokens: return l10n.usageCompactColInputOutput
        case .cost: return l10n.usageRequestColumnLabel(.cost)
        }
    }
}

/// Shared pixel-aligned column geometry between `UsageRequestTableHeaderView` and `UsageRequestCellView`.
enum UsageRequestTableColumns {
    nonisolated static let singleLineRowHeight: CGFloat = 38
    nonisolated static let twoLineRowHeight: CGFloat = 50
    nonisolated static let fixedRowHeight: CGFloat = singleLineRowHeight
    nonisolated static let headerHeight: CGFloat = 32
    nonisolated static let rowHorizontalPadding: CGFloat = 10
    nonisolated static let columnGap: CGFloat = 6

    nonisolated static func minWidth(for column: UsageRequestColumnID) -> CGFloat {
        switch column {
        case .time: return 76
        case .model: return 146
        case .cost: return 62
        case .freshInput: return 60
        case .output: return 50
        case .cacheRead: return 58
        case .cacheWrite: return 62
        case .hitRate: return 54
        case .speed: return 90
        case .firstToken: return 48
        case .duration: return 52
        }
    }

    static func alignment(for column: UsageRequestColumnID) -> NSTextAlignment {
        switch column {
        case .time, .model:
            return .left
        default:
            return .right
        }
    }

    static func sortKey(for column: UsageRequestColumnID) -> UsageRequestSortKey? {
        switch column {
        case .time: return .timeDescending
        case .cost: return .costDescending
        case .hitRate: return .cacheHitRateDescending
        case .speed: return .estimatedSpeedDescending
        case .firstToken: return .ttftAscending
        case .duration: return .durationDescending
        default: return nil
        }
    }

    nonisolated static func orderedVisibleColumns(from visible: Set<UsageRequestColumnID>) -> [UsageRequestColumnID] {
        UsageRequestColumnID.allCases.filter { !$0.isToggleable || visible.contains($0) }
    }

    nonisolated static func minimumTotalWidth(for columns: [UsageRequestColumnID]) -> CGFloat {
        guard !columns.isEmpty else { return 320 }
        let widths = columns.reduce(CGFloat(0)) { $0 + minWidth(for: $1) }
        let gaps = CGFloat(max(0, columns.count - 1)) * columnGap
        return widths + gaps + rowHorizontalPadding * 2
    }

    nonisolated static func layoutMode(
        for columns: [UsageRequestColumnID],
        availableWidth: CGFloat
    ) -> UsageRequestTableLayoutMode {
        guard availableWidth > 1 else { return .wideSingleLine }
        return availableWidth >= minimumTotalWidth(for: columns) ? .wideSingleLine : .compactTwoLine
    }

    /// Computes horizontal frames (`x`, `width`) for every visible column inside a wide single-line row.
    /// Extra width above `minimumTotalWidth` expands the `.model` column cleanly so long tiered model IDs never clip.
    static func frames(
        for columns: [UsageRequestColumnID],
        in totalWidth: CGFloat
    ) -> [(column: UsageRequestColumnID, x: CGFloat, width: CGFloat)] {
        let minTotal = minimumTotalWidth(for: columns)
        let extra = max(0, totalWidth - minTotal)
        var cursorX = rowHorizontalPadding
        var out: [(UsageRequestColumnID, CGFloat, CGFloat)] = []
        out.reserveCapacity(columns.count)
        for col in columns {
            let baseW = minWidth(for: col)
            let w = (col == .model) ? (baseW + extra) : baseW
            out.append((col, cursorX, w))
            cursorX += w + columnGap
        }
        return out
    }

    /// Computes horizontal frames for the 5-column lossless `.compactTwoLine` mode.
    /// Always fills `totalWidth` exactly with zero right-edge overflow even at the 640pt minimum window size.
    static func compactFrames(
        in totalWidth: CGFloat
    ) -> [(column: UsageRequestCompactColumn, x: CGFloat, width: CGFloat)] {
        let padX: CGFloat = totalWidth < 420 ? 6 : rowHorizontalPadding
        let gap: CGFloat = totalWidth < 420 ? 4 : columnGap
        let usable = max(120, totalWidth - padX * 2 - gap * 4)

        let idealSpeed: CGFloat = 84
        let idealCache: CGFloat = 70
        let idealTokens: CGFloat = 94
        let idealCost: CGFloat = 68
        let idealFixedSum = idealSpeed + idealCache + idealTokens + idealCost
        let minTimeModel: CGFloat = 112

        let speedW: CGFloat
        let cacheW: CGFloat
        let tokensW: CGFloat
        let costW: CGFloat
        let timeModelW: CGFloat

        if usable >= idealFixedSum + minTimeModel {
            speedW = idealSpeed
            cacheW = idealCache
            tokensW = idealTokens
            costW = idealCost
            timeModelW = usable - idealFixedSum
        } else {
            // Ultra-narrow fallback (e.g., 640pt window with expanded 208pt sidebar): scale fixed cols proportionally
            // while protecting a readable primary model column, guaranteeing sum == usable with zero clipping.
            let targetTimeModel = max(84, floor(usable * 0.30))
            let remaining = max(100, usable - targetTimeModel)
            let scale = remaining / idealFixedSum
            speedW = floor(idealSpeed * scale)
            cacheW = floor(idealCache * scale)
            tokensW = floor(idealTokens * scale)
            costW = floor(idealCost * scale)
            timeModelW = max(60, usable - (speedW + cacheW + tokensW + costW))
        }

        var cursorX = padX
        let specs: [(UsageRequestCompactColumn, CGFloat)] = [
            (.timeModel, timeModelW),
            (.speed, speedW),
            (.cache, cacheW),
            (.tokens, tokensW),
            (.cost, costW),
        ]
        var out: [(UsageRequestCompactColumn, CGFloat, CGFloat)] = []
        out.reserveCapacity(specs.count)
        for (col, w) in specs {
            out.append((col, cursorX, w))
            cursorX += w + gap
        }
        return out
    }
}

/// Native AppKit `NSScrollView` + `NSTableView` virtualized per-request telemetry table (zero horizontal scroll).
///
/// Performance & Design Contracts:
/// - Explicit dual-mode layout (`UsageRequestTableLayoutMode`): wide `38pt` single-line 10-column CC Switch layout
///   and narrow `50pt` lossless two-line 5-column layout; `hasHorizontalScroller = false` always.
/// - Fixed row height per mode (`usesAutomaticRowHeights = false`) with pure AppKit cell reuse (zero SwiftUI hosting cells).
/// - Sticky pure-AppKit sortable column header pinned vertically and synchronized with row geometry.
/// - On-demand zero-ICU formatting only for visible viewport rows (~15–20 cells mounted even for 100k+ requests).
/// - 100% dynamic `HimalayaTheme`/`HimalayaColor` palette with instant light/dark & 4-accent sync.
/// - Enforces `.overlay` scrollers via `HimalayaOverlayScroller` (`allOverlayScrollersOK`).
/// - Click opens Request Detail Sheet; `↑/↓` selects, `Return` inspects, `⌘C` copies.
struct UsageRequestTableView: NSViewRepresentable {
    let requests: [UsageRequestRecord]
    let dataRevision: UInt64
    let scrollToTopToken: UInt64
    let selectedKey: TurnKey?
    let visibleColumns: Set<UsageRequestColumnID>
    let layoutMode: UsageRequestTableLayoutMode
    let activeSortKey: UsageRequestSortKey
    let referenceDate: Date
    let theme: HimalayaTheme
    let isWindowActive: Bool
    let l10n: L10n
    let onSelectSortKey: @MainActor (UsageRequestSortKey) -> Void
    let onSelectRequest: @MainActor (TurnKey?) -> Void
    let onInspectRequest: @MainActor (TurnKey) -> Void
    let onCopySummary: @MainActor (UsageRequestRecord) -> Void
    let onFilterModel: @MainActor (String) -> Void
    let fastRowIndexLookup: (@MainActor (TurnKey) -> Int?)?

    func makeCoordinator() -> Coordinator {
        Coordinator(
            requests: requests,
            dataRevision: dataRevision,
            scrollToTopToken: scrollToTopToken,
            selectedKey: selectedKey,
            visibleColumns: visibleColumns,
            layoutMode: layoutMode,
            activeSortKey: activeSortKey,
            referenceDate: referenceDate,
            theme: theme,
            isWindowActive: isWindowActive,
            l10n: l10n,
            onSelectSortKey: onSelectSortKey,
            onSelectRequest: onSelectRequest,
            onInspectRequest: onInspectRequest,
            onCopySummary: onCopySummary,
            onFilterModel: onFilterModel,
            fastRowIndexLookup: fastRowIndexLookup
        )
    }

    func makeNSView(context: Context) -> UsageRequestScrollView {
        let scrollView = UsageRequestScrollView(frame: NSRect(x: 0, y: 0, width: 760, height: 380))
        scrollView.identifier = NSUserInterfaceItemIdentifier("usage.requests.scrollView")
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = false
        scrollView.backgroundColor = .clear
        scrollView.contentView.drawsBackground = false
        scrollView.appearance = NSAppearance(named: theme.isDark ? .darkAqua : .aqua)
        HimalayaOverlayScroller.enforce(on: scrollView, hidden: false)

        let orderedCols = UsageRequestTableColumns.orderedVisibleColumns(from: visibleColumns)
        let visibleMask = UsageRequestColumnMask(columns: orderedCols)

        let tableView = UsageRequestNSTableView(frame: scrollView.bounds)
        tableView.identifier = NSUserInterfaceItemIdentifier("usage.requests.tableView")
        tableView.style = .plain
        tableView.backgroundColor = .clear
        tableView.selectionHighlightStyle = .none
        tableView.intercellSpacing = .zero
        tableView.usesAutomaticRowHeights = false
        tableView.rowSizeStyle = .custom
        tableView.rowHeight = layoutMode.rowHeight
        tableView.columnAutoresizingStyle = .noColumnAutoresizing
        tableView.allowsMultipleSelection = false
        tableView.allowsEmptySelection = true
        tableView.allowsColumnReordering = false
        tableView.allowsColumnResizing = false
        tableView.allowsColumnSelection = false
        tableView.usesAlternatingRowBackgroundColors = false
        tableView.gridStyleMask = []
        tableView.focusRingType = .none

        let initialWidth = max(320, scrollView.contentSize.width)
        let headerView = UsageRequestTableHeaderView(
            frame: NSRect(x: 0, y: 0, width: initialWidth, height: UsageRequestTableColumns.headerHeight)
        )
        let coordinator = context.coordinator
        headerView.onSelectSortKey = { [weak coordinator] key in
            coordinator?.handleHeaderSortClick(key)
        }
        tableView.headerView = headerView

        let column = NSTableColumn(identifier: .usageRequestColumn)
        column.resizingMask = []
        column.isEditable = false
        column.minWidth = 240
        column.width = initialWidth
        tableView.addTableColumn(column)

        tableView.dataSource = coordinator
        tableView.delegate = coordinator
        tableView.target = coordinator
        tableView.action = #selector(Coordinator.handleRowClick(_:))
        tableView.onInspectSelectedRow = { [weak coordinator] in
            coordinator?.inspectSelectedRow()
        }
        tableView.onCopySelectedRow = { [weak coordinator] in
            coordinator?.copySelectedRow()
        }
        tableView.onHoverRowChanged = { [weak coordinator] oldRow, newRow in
            coordinator?.handleHoverRowChanged(from: oldRow, to: newRow)
        }
        tableView.contextMenuProvider = { [weak coordinator] row in
            coordinator?.makeContextMenu(forRow: row)
        }

        scrollView.documentView = tableView
        coordinator.attach(scrollView: scrollView, tableView: tableView, headerView: headerView)
        headerView.configure(
            layoutMode: layoutMode,
            columns: orderedCols,
            visibleColumnMask: visibleMask,
            activeSortKey: activeSortKey,
            strings: coordinator.localizedStrings,
            palette: coordinator.currentPalette
        )
        tableView.reloadData()
        scrollView.syncColumnWidthIfNeeded()
        coordinator.syncInitialSelection()
        return scrollView
    }

    func updateNSView(_ scrollView: UsageRequestScrollView, context: Context) {
        context.coordinator.update(
            requests: requests,
            dataRevision: dataRevision,
            scrollToTopToken: scrollToTopToken,
            selectedKey: selectedKey,
            visibleColumns: visibleColumns,
            layoutMode: layoutMode,
            activeSortKey: activeSortKey,
            referenceDate: referenceDate,
            theme: theme,
            isWindowActive: isWindowActive,
            l10n: l10n,
            onSelectSortKey: onSelectSortKey,
            onSelectRequest: onSelectRequest,
            onInspectRequest: onInspectRequest,
            onCopySummary: onCopySummary,
            onFilterModel: onFilterModel,
            fastRowIndexLookup: fastRowIndexLookup,
            scrollView: scrollView
        )
    }

    // MARK: - Coordinator

    @MainActor
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        private var requests: [UsageRequestRecord]
        private var lastDataRevision: UInt64
        private var lastScrollToTopToken: UInt64
        private var lastSelectedKey: TurnKey?
        private var orderedColumns: [UsageRequestColumnID]
        private var visibleColumnMask: UsageRequestColumnMask
        private var lastVisibleColumns: Set<UsageRequestColumnID>
        private var lastLayoutMode: UsageRequestTableLayoutMode
        private var lastActiveSortKey: UsageRequestSortKey
        private var referenceDate: Date
        private var referenceLocalYear: Int32
        private var referenceLocalYearDay: Int32
        private var lastTheme: HimalayaTheme
        private var lastIsWindowActive: Bool
        private var lastLanguage: ResolvedLanguage
        private var l10n: L10n
        fileprivate private(set) var localizedStrings: UsageRequestTableLocalizedStrings
        fileprivate private(set) var currentPalette: UsageRequestTablePalette

        private var onSelectSortKey: @MainActor (UsageRequestSortKey) -> Void
        private var onSelectRequest: @MainActor (TurnKey?) -> Void
        private var onInspectRequest: @MainActor (TurnKey) -> Void
        private var onCopySummary: @MainActor (UsageRequestRecord) -> Void
        private var onFilterModel: @MainActor (String) -> Void
        private var fastRowIndexLookup: (@MainActor (TurnKey) -> Int?)?

        private weak var scrollView: UsageRequestScrollView?
        private weak var tableView: UsageRequestNSTableView?
        private weak var headerView: UsageRequestTableHeaderView?
        private var lastSelectedRow: Int = -1
        private var isSyncingSelectionProgrammatically = false
        private var contextMenuRow: Int = -1

        init(
            requests: [UsageRequestRecord],
            dataRevision: UInt64,
            scrollToTopToken: UInt64,
            selectedKey: TurnKey?,
            visibleColumns: Set<UsageRequestColumnID>,
            layoutMode: UsageRequestTableLayoutMode,
            activeSortKey: UsageRequestSortKey,
            referenceDate: Date,
            theme: HimalayaTheme,
            isWindowActive: Bool,
            l10n: L10n,
            onSelectSortKey: @escaping @MainActor (UsageRequestSortKey) -> Void,
            onSelectRequest: @escaping @MainActor (TurnKey?) -> Void,
            onInspectRequest: @escaping @MainActor (TurnKey) -> Void,
            onCopySummary: @escaping @MainActor (UsageRequestRecord) -> Void,
            onFilterModel: @escaping @MainActor (String) -> Void,
            fastRowIndexLookup: (@MainActor (TurnKey) -> Int?)?
        ) {
            self.requests = requests
            self.lastDataRevision = dataRevision
            self.lastScrollToTopToken = scrollToTopToken
            self.lastSelectedKey = selectedKey
            self.lastVisibleColumns = visibleColumns
            let initialOrdered = UsageRequestTableColumns.orderedVisibleColumns(from: visibleColumns)
            self.orderedColumns = initialOrdered
            self.visibleColumnMask = UsageRequestColumnMask(columns: initialOrdered)
            self.lastLayoutMode = layoutMode
            self.lastActiveSortKey = activeSortKey
            self.referenceDate = referenceDate
            let localRef = UsageViewModel.localYearAndDay(for: referenceDate)
            self.referenceLocalYear = localRef.year
            self.referenceLocalYearDay = localRef.yearDay
            self.lastTheme = theme
            self.lastIsWindowActive = isWindowActive
            self.lastLanguage = l10n.lang
            self.l10n = l10n
            self.localizedStrings = UsageRequestTableLocalizedStrings.resolve(l10n: l10n)
            self.currentPalette = UsageRequestTablePalette.resolve(theme: theme)
            self.onSelectSortKey = onSelectSortKey
            self.onSelectRequest = onSelectRequest
            self.onInspectRequest = onInspectRequest
            self.onCopySummary = onCopySummary
            self.onFilterModel = onFilterModel
            self.fastRowIndexLookup = fastRowIndexLookup
        }

        fileprivate func attach(
            scrollView: UsageRequestScrollView,
            tableView: UsageRequestNSTableView,
            headerView: UsageRequestTableHeaderView
        ) {
            self.scrollView = scrollView
            self.tableView = tableView
            self.headerView = headerView
        }

        func syncInitialSelection() {
            guard let key = lastSelectedKey, let tableView else { return }
            if let idx = findRowIndex(for: key) {
                applyProgrammaticSelection(row: idx, tableView: tableView)
            }
        }

        func handleHeaderSortClick(_ key: UsageRequestSortKey) {
            onSelectSortKey(key)
        }

        func update(
            requests: [UsageRequestRecord],
            dataRevision: UInt64,
            scrollToTopToken: UInt64,
            selectedKey: TurnKey?,
            visibleColumns: Set<UsageRequestColumnID>,
            layoutMode: UsageRequestTableLayoutMode,
            activeSortKey: UsageRequestSortKey,
            referenceDate: Date,
            theme: HimalayaTheme,
            isWindowActive: Bool,
            l10n: L10n,
            onSelectSortKey: @escaping @MainActor (UsageRequestSortKey) -> Void,
            onSelectRequest: @escaping @MainActor (TurnKey?) -> Void,
            onInspectRequest: @escaping @MainActor (TurnKey) -> Void,
            onCopySummary: @escaping @MainActor (UsageRequestRecord) -> Void,
            onFilterModel: @escaping @MainActor (String) -> Void,
            fastRowIndexLookup: (@MainActor (TurnKey) -> Int?)?,
            scrollView: UsageRequestScrollView
        ) {
            self.onSelectSortKey = onSelectSortKey
            self.onSelectRequest = onSelectRequest
            self.onInspectRequest = onInspectRequest
            self.onCopySummary = onCopySummary
            self.onFilterModel = onFilterModel
            self.fastRowIndexLookup = fastRowIndexLookup
            self.l10n = l10n
            if abs(referenceDate.timeIntervalSince(self.referenceDate)) >= 1.0 {
                self.referenceDate = referenceDate
                let localRef = UsageViewModel.localYearAndDay(for: referenceDate)
                self.referenceLocalYear = localRef.year
                self.referenceLocalYearDay = localRef.yearDay
            }

            let dataChanged = dataRevision != lastDataRevision
            let scrollResetRequested = scrollToTopToken != lastScrollToTopToken
            let columnsChanged = visibleColumns != lastVisibleColumns
            let layoutModeChanged = layoutMode != lastLayoutMode
            let sortChanged = activeSortKey != lastActiveSortKey
            let themeChanged = theme != lastTheme
            let activeChanged = isWindowActive != lastIsWindowActive
            let languageChanged = l10n.lang != lastLanguage
            let selectionChanged = selectedKey != lastSelectedKey

            self.lastDataRevision = dataRevision
            self.lastScrollToTopToken = scrollToTopToken
            self.lastSelectedKey = selectedKey
            self.lastVisibleColumns = visibleColumns
            self.lastLayoutMode = layoutMode
            self.lastActiveSortKey = activeSortKey
            self.lastTheme = theme
            self.lastIsWindowActive = isWindowActive
            self.lastLanguage = l10n.lang

            if columnsChanged {
                let updatedOrdered = UsageRequestTableColumns.orderedVisibleColumns(from: visibleColumns)
                self.orderedColumns = updatedOrdered
                self.visibleColumnMask = UsageRequestColumnMask(columns: updatedOrdered)
            }

            if languageChanged {
                self.localizedStrings = UsageRequestTableLocalizedStrings.resolve(l10n: l10n)
            }

            if themeChanged {
                self.currentPalette = UsageRequestTablePalette.resolve(theme: theme)
                scrollView.appearance = NSAppearance(named: theme.isDark ? .darkAqua : .aqua)
            }
            HimalayaOverlayScroller.enforce(on: scrollView, hidden: false)

            if columnsChanged || layoutModeChanged || sortChanged || themeChanged || languageChanged {
                headerView?.configure(
                    layoutMode: layoutMode,
                    columns: orderedColumns,
                    visibleColumnMask: visibleColumnMask,
                    activeSortKey: activeSortKey,
                    strings: localizedStrings,
                    palette: currentPalette
                )
            }

            guard let tableView else { return }

            if layoutModeChanged {
                tableView.rowHeight = layoutMode.rowHeight
            }

            if dataChanged || layoutModeChanged {
                if dataChanged {
                    let previousRequests = self.requests
                    self.requests = requests
                    if previousRequests.count >= 1_000 {
                        Task.detached(priority: .utility) {
                            _ = previousRequests
                        }
                    }
                    tableView.resetHoveredRow()
                }
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                tableView.reloadData()
                CATransaction.commit()
                if let key = selectedKey, let idx = findRowIndex(for: key) {
                    applyProgrammaticSelection(row: idx, tableView: tableView)
                } else {
                    applyProgrammaticSelection(row: -1, tableView: tableView)
                }
            } else if columnsChanged || themeChanged || activeChanged || languageChanged {
                refreshVisibleCells(in: tableView)
            } else if selectionChanged {
                if let key = selectedKey, let idx = findRowIndex(for: key) {
                    applyProgrammaticSelection(row: idx, tableView: tableView)
                } else {
                    applyProgrammaticSelection(row: -1, tableView: tableView)
                }
            }

            if scrollResetRequested {
                scrollView.contentView.scroll(to: .zero)
                scrollView.reflectScrolledClipView(scrollView.contentView)
            }
            scrollView.syncColumnWidthIfNeeded()
        }

        // MARK: NSTableViewDataSource

        func numberOfRows(in tableView: NSTableView) -> Int {
            requests.count
        }

        // MARK: NSTableViewDelegate

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            guard row >= 0, row < requests.count else { return nil }
            let cell: UsageRequestCellView
            if let reused = tableView.makeView(withIdentifier: .usageRequestRowCell, owner: self) as? UsageRequestCellView {
                cell = reused
            } else {
                cell = UsageRequestCellView()
                cell.identifier = .usageRequestRowCell
            }
            configure(cell: cell, at: row, in: tableView)
            return cell
        }

        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !isSyncingSelectionProgrammatically, let tableView else { return }
            let prevRow = lastSelectedRow
            let newRow = tableView.selectedRow
            lastSelectedRow = newRow

            if prevRow >= 0, prevRow < requests.count {
                refreshRowStyle(prevRow, in: tableView)
            }
            if newRow >= 0, newRow < requests.count {
                refreshRowStyle(newRow, in: tableView)
                let key = requests[newRow].turnKey
                lastSelectedKey = key
                onSelectRequest(key)
            } else {
                lastSelectedKey = nil
                onSelectRequest(nil)
            }
        }

        // MARK: Actions

        @objc
        func handleRowClick(_ sender: Any?) {
            guard let tableView else { return }
            let clickedRow = tableView.clickedRow
            guard clickedRow >= 0, clickedRow < requests.count else { return }
            let record = requests[clickedRow]
            lastSelectedKey = record.turnKey
            onInspectRequest(record.turnKey)
        }

        func inspectSelectedRow() {
            guard let tableView else { return }
            let row = tableView.selectedRow
            guard row >= 0, row < requests.count else { return }
            onInspectRequest(requests[row].turnKey)
        }

        func copySelectedRow() {
            guard let tableView else { return }
            let row = tableView.selectedRow
            guard row >= 0, row < requests.count else { return }
            onCopySummary(requests[row])
        }

        func handleHoverRowChanged(from oldRow: Int, to newRow: Int) {
            guard let tableView else { return }
            if oldRow >= 0, oldRow < requests.count {
                refreshRowStyle(oldRow, in: tableView)
            }
            if newRow >= 0, newRow < requests.count {
                refreshRowStyle(newRow, in: tableView)
            }
        }

        func makeContextMenu(forRow row: Int) -> NSMenu? {
            guard row >= 0, row < requests.count else { return nil }
            contextMenuRow = row
            let menu = NSMenu(title: "")

            let inspectItem = NSMenuItem(
                title: l10n.usageContextInspectDetail,
                action: #selector(contextInspectRow),
                keyEquivalent: ""
            )
            inspectItem.target = self
            menu.addItem(inspectItem)

            let copyItem = NSMenuItem(
                title: l10n.usageContextCopySummary,
                action: #selector(contextCopyRowSummary),
                keyEquivalent: ""
            )
            copyItem.target = self
            menu.addItem(copyItem)

            menu.addItem(.separator())

            let filterItem = NSMenuItem(
                title: l10n.usageContextFilterModel,
                action: #selector(contextFilterRowModel),
                keyEquivalent: ""
            )
            filterItem.target = self
            menu.addItem(filterItem)
            return menu
        }

        @objc
        private func contextInspectRow() {
            guard contextMenuRow >= 0, contextMenuRow < requests.count else { return }
            onInspectRequest(requests[contextMenuRow].turnKey)
        }

        @objc
        private func contextCopyRowSummary() {
            guard contextMenuRow >= 0, contextMenuRow < requests.count else { return }
            onCopySummary(requests[contextMenuRow])
        }

        @objc
        private func contextFilterRowModel() {
            guard contextMenuRow >= 0, contextMenuRow < requests.count else { return }
            onFilterModel(requests[contextMenuRow].canonicalFamilyID)
        }

        // MARK: Helpers

        private func findRowIndex(for key: TurnKey) -> Int? {
            if lastSelectedRow >= 0,
               lastSelectedRow < requests.count,
               requests[lastSelectedRow].turnKey == key {
                return lastSelectedRow
            }
            if let fastIdx = fastRowIndexLookup?(key),
               fastIdx >= 0,
               fastIdx < requests.count,
               requests[fastIdx].turnKey == key {
                return fastIdx
            }
            return requests.firstIndex(where: { $0.turnKey == key })
        }

        private func applyProgrammaticSelection(row: Int, tableView: UsageRequestNSTableView) {
            let prev = lastSelectedRow
            if row < 0 && prev < 0 && tableView.selectedRow < 0 {
                return
            }
            isSyncingSelectionProgrammatically = true
            if row >= 0, row < requests.count {
                tableView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
                lastSelectedRow = row
            } else {
                tableView.deselectAll(nil)
                lastSelectedRow = -1
            }
            isSyncingSelectionProgrammatically = false
            if prev >= 0, prev < requests.count {
                refreshRowStyle(prev, in: tableView)
            }
            if row >= 0, row < requests.count {
                refreshRowStyle(row, in: tableView)
            }
        }

        private func refreshVisibleCells(in tableView: UsageRequestNSTableView) {
            let visibleRange = tableView.rows(in: tableView.visibleRect)
            guard visibleRange.length > 0 else { return }
            let upper = min(requests.count, visibleRange.location + visibleRange.length)
            for row in visibleRange.location..<upper {
                if let cell = tableView.view(atColumn: 0, row: row, makeIfNecessary: false) as? UsageRequestCellView {
                    configure(cell: cell, at: row, in: tableView)
                }
            }
        }

        private func refreshRowStyle(_ row: Int, in tableView: UsageRequestNSTableView) {
            guard let cell = tableView.view(atColumn: 0, row: row, makeIfNecessary: false) as? UsageRequestCellView else {
                return
            }
            let isSelected = (tableView.selectedRow == row)
            let isHovered = (tableView.hoveredRow == row)
            cell.updateHighlight(
                isSelected: isSelected,
                isHovered: isHovered,
                isWindowActive: lastIsWindowActive,
                palette: currentPalette
            )
        }

        private func configure(cell: UsageRequestCellView, at row: Int, in tableView: NSTableView) {
            let record = requests[row]
            let isSelected = (tableView.selectedRow == row)
            let isHovered = ((tableView as? UsageRequestNSTableView)?.hoveredRow == row)
            cell.configure(
                record: record,
                layoutMode: lastLayoutMode,
                columns: orderedColumns,
                visibleColumnMask: visibleColumnMask,
                showTopDivider: row > 0,
                referenceLocalYear: referenceLocalYear,
                referenceLocalYearDay: referenceLocalYearDay,
                l10n: l10n,
                strings: localizedStrings,
                palette: currentPalette,
                isSelected: isSelected,
                isHovered: isHovered,
                isWindowActive: lastIsWindowActive
            )
        }
    }
}

// MARK: - AppKit Scroll, Sticky Header & Table Subclasses

@MainActor
final class UsageRequestScrollView: NSScrollView {
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        HimalayaOverlayScroller.enforce(on: self, hidden: false)
    }

    override func layout() {
        super.layout()
        HimalayaOverlayScroller.enforce(on: self, hidden: false)
        syncColumnWidthIfNeeded()
    }

    /// Always locks table width to the scroll view's viewport width (zero horizontal scrolling ever).
    func syncColumnWidthIfNeeded() {
        guard let tableView = documentView as? NSTableView,
              let column = tableView.tableColumns.first else {
            return
        }
        let targetWidth = contentSize.width
        guard targetWidth > 1 else { return }
        if abs(column.width - targetWidth) > 0.5 || abs(tableView.frame.size.width - targetWidth) > 0.5 {
            column.width = targetWidth
            var frame = tableView.frame
            frame.size.width = targetWidth
            tableView.frame = frame
            if let header = tableView.headerView {
                var hFrame = header.frame
                hFrame.size.width = targetWidth
                header.frame = hFrame
                header.needsLayout = true
            }
        }
    }
}

@MainActor
private final class UsageRequestTableHeaderView: NSTableHeaderView {
    var onSelectSortKey: (@MainActor (UsageRequestSortKey) -> Void)?

    private var layoutMode: UsageRequestTableLayoutMode = .wideSingleLine
    private var columns: [UsageRequestColumnID] = []
    private var visibleColumnMask: UsageRequestColumnMask = []
    private var activeSortKey: UsageRequestSortKey = .timeDescending
    private var labelsByColumn: [UsageRequestColumnID: NSTextField] = [:]
    private var compactLabelsByColumn: [UsageRequestCompactColumn: NSTextField] = [:]
    private let bottomDividerLayer = CALayer()
    private var columnHitRects: [(UsageRequestSortKey, NSRect)] = []

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.addSublayer(bottomDividerLayer)

        for col in UsageRequestColumnID.allCases {
            let field = Self.makeHeaderLabel(alignment: UsageRequestTableColumns.alignment(for: col))
            addSubview(field)
            labelsByColumn[col] = field
        }
        for col in UsageRequestCompactColumn.allCases {
            let field = Self.makeHeaderLabel(alignment: col.alignment)
            field.isHidden = true
            addSubview(field)
            compactLabelsByColumn[col] = field
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        // Suppress AppKit's default opaque grey NSTableHeaderView chrome; render pure transparent design-system header.
    }

    func configure(
        layoutMode: UsageRequestTableLayoutMode,
        columns: [UsageRequestColumnID],
        visibleColumnMask: UsageRequestColumnMask,
        activeSortKey: UsageRequestSortKey,
        strings: UsageRequestTableLocalizedStrings,
        palette: UsageRequestTablePalette
    ) {
        self.layoutMode = layoutMode
        self.columns = columns
        self.visibleColumnMask = visibleColumnMask
        self.activeSortKey = activeSortKey
        layer?.backgroundColor = palette.headerSurfaceCG
        bottomDividerLayer.backgroundColor = palette.borderSubtleCG

        switch layoutMode {
        case .wideSingleLine:
            for col in UsageRequestCompactColumn.allCases {
                if let field = compactLabelsByColumn[col], !field.isHidden {
                    field.isHidden = true
                }
            }
            for col in UsageRequestColumnID.allCases {
                guard let field = labelsByColumn[col] else { continue }
                if !visibleColumnMask.contains(col) {
                    if !field.isHidden {
                        field.isHidden = true
                    }
                    continue
                }
                if field.isHidden {
                    field.isHidden = false
                }
                let baseTitle = strings.wideHeaderTitle(for: col)
                let colSort = UsageRequestTableColumns.sortKey(for: col)
                applyHeaderLabelStyle(
                    field: field,
                    baseTitle: baseTitle,
                    columnSortKey: colSort,
                    activeSortKey: activeSortKey,
                    palette: palette
                )
            }

        case .compactTwoLine:
            for col in UsageRequestColumnID.allCases {
                if let field = labelsByColumn[col], !field.isHidden {
                    field.isHidden = true
                }
            }
            for col in UsageRequestCompactColumn.allCases {
                guard let field = compactLabelsByColumn[col] else { continue }
                if field.isHidden {
                    field.isHidden = false
                }
                applyHeaderLabelStyle(
                    field: field,
                    baseTitle: strings.compactHeaderTitle(for: col),
                    columnSortKey: col.sortKey,
                    activeSortKey: activeSortKey,
                    palette: palette
                )
            }
        }
        needsLayout = true
    }

    private func applyHeaderLabelStyle(
        field: NSTextField,
        baseTitle: String,
        columnSortKey: UsageRequestSortKey?,
        activeSortKey: UsageRequestSortKey,
        palette: UsageRequestTablePalette
    ) {
        let isActiveSort: Bool
        if let columnSortKey {
            if columnSortKey == .estimatedSpeedDescending {
                isActiveSort = (activeSortKey == .estimatedSpeedDescending || activeSortKey == .decodeSpeedDescending)
            } else {
                isActiveSort = (columnSortKey == activeSortKey)
            }
        } else {
            isActiveSort = false
        }
        if isActiveSort {
            let arrow = (activeSortKey == .ttftAscending) ? "↑" : "↓"
            field.stringValue = "\(baseTitle) \(arrow)"
            field.textColor = palette.accentText
            field.font = UsageRequestAssets.headerActiveFont
        } else {
            field.stringValue = baseTitle
            field.textColor = palette.textSecondary
            field.font = UsageRequestAssets.headerFont
        }
    }

    override func layout() {
        super.layout()
        let w = bounds.width
        let h = bounds.height
        guard w > 1, h > 1 else { return }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let hairline = 1.0 / (window?.backingScaleFactor ?? 2.0)
        bottomDividerLayer.frame = CGRect(x: 0, y: h - hairline, width: w, height: hairline)
        CATransaction.commit()

        columnHitRects.removeAll(keepingCapacity: true)
        let labelH: CGFloat = 16
        let labelY = floor((h - labelH) / 2.0)

        switch layoutMode {
        case .wideSingleLine:
            let layoutFrames = UsageRequestTableColumns.frames(for: columns, in: w)
            for entry in layoutFrames {
                if let field = labelsByColumn[entry.column] {
                    field.frame = NSRect(x: entry.x, y: labelY, width: entry.width, height: labelH)
                }
                if let sortKey = UsageRequestTableColumns.sortKey(for: entry.column) {
                    columnHitRects.append((sortKey, NSRect(x: entry.x - 2, y: 0, width: entry.width + 4, height: h)))
                }
            }

        case .compactTwoLine:
            let layoutFrames = UsageRequestTableColumns.compactFrames(in: w)
            for entry in layoutFrames {
                if let field = compactLabelsByColumn[entry.column] {
                    field.frame = NSRect(x: entry.x, y: labelY, width: entry.width, height: labelH)
                }
                if let sortKey = entry.column.sortKey {
                    columnHitRects.append((sortKey, NSRect(x: entry.x - 2, y: 0, width: entry.width + 4, height: h)))
                }
            }
        }
    }

    override func mouseDown(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        for (sortKey, rect) in columnHitRects where rect.contains(pt) {
            onSelectSortKey?(sortKey)
            return
        }
    }

    private static func makeHeaderLabel(alignment: NSTextAlignment) -> NSTextField {
        let field = NSTextField(labelWithString: "")
        field.font = UsageRequestAssets.headerFont
        field.alignment = alignment
        field.lineBreakMode = .byTruncatingTail
        field.maximumNumberOfLines = 1
        field.isBezeled = false
        field.drawsBackground = false
        field.isEditable = false
        field.isSelectable = false
        return field
    }
}

@MainActor
private final class UsageRequestNSTableView: NSTableView {
    var onInspectSelectedRow: (@MainActor () -> Void)?
    var onCopySelectedRow: (@MainActor () -> Void)?
    var onHoverRowChanged: (@MainActor (Int, Int) -> Void)?
    var contextMenuProvider: (@MainActor (Int) -> NSMenu?)?

    private(set) var hoveredRow: Int = -1
    private var hoverTrackingArea: NSTrackingArea?

    override var acceptsFirstResponder: Bool { true }

    func resetHoveredRow() {
        hoveredRow = -1
    }

    private func updateHoveredRow(to newRow: Int) {
        guard newRow != hoveredRow else { return }
        let old = hoveredRow
        hoveredRow = newRow
        onHoverRowChanged?(old, newRow)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = hoverTrackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        let point = convert(event.locationInWindow, from: nil)
        updateHoveredRow(to: row(at: point))
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        updateHoveredRow(to: -1)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let point = convert(event.locationInWindow, from: nil)
        let row = row(at: point)
        guard row >= 0, row < numberOfRows else { return nil }
        return contextMenuProvider?(row)
    }

    override func keyDown(with event: NSEvent) {
        guard HimalayaKeyboardSafety.canHandleCustomKeyEvent() else {
            super.keyDown(with: event)
            return
        }
        // Return / Enter opens Detail Sheet for keyboard-selected row.
        if event.keyCode == 36 || event.keyCode == 76 {
            if selectedRow >= 0 && selectedRow < numberOfRows {
                onInspectSelectedRow?()
                return
            }
        }
        super.keyDown(with: event)
    }

    @objc
    func copy(_ sender: Any?) {
        onCopySelectedRow?()
    }

    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(copy(_:)) {
            return selectedRow >= 0 && selectedRow < numberOfRows
        }
        return super.validateUserInterfaceItem(item)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if window?.firstResponder === self {
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            if flags == .command,
               event.charactersIgnoringModifiers?.lowercased() == "c",
               selectedRow >= 0,
               selectedRow < numberOfRows {
                onCopySelectedRow?()
                return true
            }
        }
        return super.performKeyEquivalent(with: event)
    }
}

// MARK: - Pure AppKit Reusable Cell (Dual-Mode: Wide 38pt Single-Line & Compact 50pt Two-Line)

@MainActor
private final class UsageRequestCellView: NSTableCellView {
    private let highlightLayer = CALayer()
    private let topDividerLayer = CALayer()

    private var labelsByColumn: [UsageRequestColumnID: NSTextField] = [:]
    private var compactPrimaryByColumn: [UsageRequestCompactColumn: NSTextField] = [:]
    private var compactSecondaryByColumn: [UsageRequestCompactColumn: NSTextField] = [:]

    private var layoutMode: UsageRequestTableLayoutMode = .wideSingleLine
    private var visibleColumns: [UsageRequestColumnID] = []
    private var visibleColumnMask: UsageRequestColumnMask = []
    private var showTopDivider: Bool = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = false

        highlightLayer.cornerRadius = 6
        layer?.addSublayer(highlightLayer)
        layer?.addSublayer(topDividerLayer)

        for col in UsageRequestColumnID.allCases {
            let font: NSFont
            switch col {
            case .time:
                font = UsageRequestAssets.timeFont
            case .model:
                font = UsageRequestAssets.modelMonoFont
            case .cost:
                font = UsageRequestAssets.costFont
            case .hitRate:
                font = UsageRequestAssets.metricSemiboldFont
            default:
                font = UsageRequestAssets.metricRegularFont
            }
            let field = Self.makeLabel(font: font, alignment: UsageRequestTableColumns.alignment(for: col))
            if col == .model {
                field.lineBreakMode = .byTruncatingMiddle
            }
            addSubview(field)
            labelsByColumn[col] = field
        }

        for col in UsageRequestCompactColumn.allCases {
            let primaryFont: NSFont
            switch col {
            case .timeModel:
                primaryFont = UsageRequestAssets.modelMonoFont
            case .speed, .cache:
                primaryFont = UsageRequestAssets.metricSemiboldFont
            case .tokens:
                primaryFont = UsageRequestAssets.metricRegularFont
            case .cost:
                primaryFont = UsageRequestAssets.costFont
            }
            let primary = Self.makeLabel(font: primaryFont, alignment: col.alignment)
            if col == .timeModel {
                primary.lineBreakMode = .byTruncatingMiddle
            }
            primary.isHidden = true
            addSubview(primary)
            compactPrimaryByColumn[col] = primary

            let secondary = Self.makeLabel(font: UsageRequestAssets.sublineFont, alignment: col.alignment)
            secondary.isHidden = true
            addSubview(secondary)
            compactSecondaryByColumn[col] = secondary
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var isFlipped: Bool { true }

    func configure(
        record: UsageRequestRecord,
        layoutMode: UsageRequestTableLayoutMode,
        columns: [UsageRequestColumnID],
        visibleColumnMask: UsageRequestColumnMask,
        showTopDivider: Bool,
        referenceLocalYear: Int32,
        referenceLocalYearDay: Int32,
        l10n: L10n,
        strings: UsageRequestTableLocalizedStrings,
        palette: UsageRequestTablePalette,
        isSelected: Bool,
        isHovered: Bool,
        isWindowActive: Bool
    ) {
        self.layoutMode = layoutMode
        self.visibleColumns = columns
        self.visibleColumnMask = visibleColumnMask
        self.showTopDivider = showTopDivider

        switch layoutMode {
        case .wideSingleLine:
            for col in UsageRequestCompactColumn.allCases {
                if let primary = compactPrimaryByColumn[col], !primary.isHidden {
                    primary.isHidden = true
                }
                if let secondary = compactSecondaryByColumn[col], !secondary.isHidden {
                    secondary.isHidden = true
                }
            }
            for col in UsageRequestColumnID.allCases {
                guard let field = labelsByColumn[col] else { continue }
                if !visibleColumnMask.contains(col) {
                    if !field.isHidden {
                        field.isHidden = true
                    }
                    continue
                }
                if field.isHidden {
                    field.isHidden = false
                }
                switch col {
                case .time:
                    let timeText = UsageViewModel.formatLocalRequestRowTime(
                        record.timestamp,
                        referenceYear: referenceLocalYear,
                        referenceYearDay: referenceLocalYearDay
                    )
                    Self.setText(field, timeText)
                    field.textColor = palette.textSecondary

                case .model:
                    Self.setText(field, record.effectiveDisplayModelID)
                    field.textColor = palette.textPrimary

                case .cost:
                    if record.isPriced {
                        Self.setText(field, UsageViewModel.formatDetailedCostUSD(record.totalCostUSD))
                        field.textColor = palette.textPrimary
                    } else {
                        Self.setText(field, strings.unpricedShort)
                        field.textColor = palette.statusAmber
                    }

                case .freshInput:
                    Self.setText(field, UsageViewModel.formatCCSwitchTokens(record.inputTokens))
                    field.textColor = palette.textPrimary

                case .output:
                    Self.setText(field, UsageViewModel.formatCCSwitchTokens(record.outputTokens))
                    field.textColor = palette.textPrimary

                case .cacheRead:
                    Self.setText(field, UsageViewModel.formatCCSwitchTokens(record.cacheReadTokens))
                    field.textColor = record.cacheReadTokens > 0 ? palette.textPrimary : palette.textTertiary

                case .cacheWrite:
                    Self.setText(field, UsageViewModel.formatCCSwitchTokens(record.cacheWriteTokens))
                    field.textColor = record.cacheWriteTokens > 0 ? palette.textPrimary : palette.textTertiary

                case .hitRate:
                    let tone = UsageCacheTone.classify(record.cacheHitRate)
                    Self.setText(field, UsageViewModel.formatCCSwitchHitRate(record.cacheHitRate))
                    field.textColor = palette.cacheColor(for: tone)

                case .speed:
                    let text = strings.formatPrimarySpeed(for: record)
                    Self.setText(field, text)
                    field.textColor = record.speedMeasurementKind == .exactDecode
                        ? palette.textPrimary
                        : palette.textTertiary
                    let tip = strings.speedTooltip(for: record)
                    if field.toolTip != tip {
                        field.toolTip = tip
                    }

                case .firstToken:
                    let text = UsageViewModel.formatExactSeconds(record.ttftMs.map(Double.init))
                    Self.setText(field, text)
                    field.textColor = record.ttftMs != nil ? palette.textSecondary : palette.textTertiary

                case .duration:
                    let text = UsageViewModel.formatExactSeconds(record.totalDurationMs.map(Double.init))
                    Self.setText(field, text)
                    field.textColor = record.totalDurationMs != nil ? palette.textSecondary : palette.textTertiary
                }
            }

        case .compactTwoLine:
            for col in UsageRequestColumnID.allCases {
                if let field = labelsByColumn[col], !field.isHidden {
                    field.isHidden = true
                }
            }
            for col in UsageRequestCompactColumn.allCases {
                guard let primary = compactPrimaryByColumn[col],
                      let secondary = compactSecondaryByColumn[col] else { continue }
                if primary.isHidden {
                    primary.isHidden = false
                }
                if secondary.isHidden {
                    secondary.isHidden = false
                }
                secondary.textColor = palette.textTertiary

                switch col {
                case .timeModel:
                    Self.setText(primary, record.effectiveDisplayModelID)
                    primary.textColor = palette.textPrimary
                    let timeText = UsageViewModel.formatLocalRequestRowTime(
                        record.timestamp,
                        referenceYear: referenceLocalYear,
                        referenceYearDay: referenceLocalYearDay
                    )
                    Self.setText(secondary, timeText)

                case .speed:
                    let speedText = strings.formatPrimarySpeed(for: record)
                    Self.setText(primary, speedText)
                    primary.textColor = record.speedMeasurementKind == .exactDecode
                        ? palette.textPrimary
                        : palette.textTertiary
                    let tip = strings.speedTooltip(for: record)
                    if primary.toolTip != tip {
                        primary.toolTip = tip
                    }
                    if let ttftMs = record.ttftMs {
                        let ttftText = UsageViewModel.formatExactSeconds(Double(ttftMs))
                        Self.setText(secondary, l10n.usageCompactFirstTokenShort(ttftText))
                    } else {
                        Self.setText(secondary, "—")
                    }

                case .cache:
                    let tone = UsageCacheTone.classify(record.cacheHitRate)
                    Self.setText(primary, UsageViewModel.formatCCSwitchHitRate(record.cacheHitRate))
                    primary.textColor = palette.cacheColor(for: tone)
                    let cacheReadText = UsageViewModel.formatCCSwitchTokens(record.cacheReadTokens)
                    if visibleColumnMask.contains(.cacheWrite) && record.cacheWriteTokens > 0 {
                        let writeText = UsageViewModel.formatCCSwitchTokens(record.cacheWriteTokens)
                        Self.setText(secondary, "\(cacheReadText) · +\(writeText)")
                    } else {
                        Self.setText(secondary, cacheReadText)
                    }

                case .tokens:
                    let inText = UsageViewModel.formatCCSwitchTokens(record.inputTokens)
                    let outText = UsageViewModel.formatCCSwitchTokens(record.outputTokens)
                    Self.setText(primary, "\(inText) / \(outText)")
                    primary.textColor = palette.textPrimary
                    let totalText = UsageViewModel.formatCCSwitchTokens(record.totalTokens)
                    Self.setText(secondary, l10n.usageCompactTotalTokensShort(totalText))

                case .cost:
                    if record.isPriced {
                        Self.setText(primary, UsageViewModel.formatDetailedCostUSD(record.totalCostUSD))
                        primary.textColor = palette.textPrimary
                    } else {
                        Self.setText(primary, strings.unpricedShort)
                        primary.textColor = palette.statusAmber
                    }
                    if let totalDurationMs = record.totalDurationMs {
                        let durText = UsageViewModel.formatExactSeconds(Double(totalDurationMs))
                        Self.setText(secondary, l10n.usageTotalDurationShort(durText))
                    } else {
                        Self.setText(secondary, "—")
                    }
                }
            }
        }

        topDividerLayer.backgroundColor = palette.borderSubtleCG
        topDividerLayer.isHidden = !showTopDivider

        updateHighlight(
            isSelected: isSelected,
            isHovered: isHovered,
            isWindowActive: isWindowActive,
            palette: palette
        )
        needsLayout = true
    }

    @inline(__always)
    private static func setText(_ label: NSTextField, _ value: String) {
        if label.stringValue != value {
            label.stringValue = value
        }
    }

    func updateHighlight(
        isSelected: Bool,
        isHovered: Bool,
        isWindowActive: Bool,
        palette: UsageRequestTablePalette
    ) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if isSelected {
            highlightLayer.backgroundColor = isWindowActive ? palette.selectedAccentCG : palette.selectedNeutralCG
        } else if isHovered {
            highlightLayer.backgroundColor = palette.hoverNeutralCG
        } else {
            highlightLayer.backgroundColor = palette.clearCG
        }
        CATransaction.commit()
    }

    override func layout() {
        super.layout()
        let w = bounds.width
        let h = bounds.height
        guard w > 1, h > 1 else { return }

        let padX: CGFloat = (layoutMode == .compactTwoLine && w < 420) ? 6 : UsageRequestTableColumns.rowHorizontalPadding

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        let hairline = 1.0 / (window?.backingScaleFactor ?? 2.0)
        topDividerLayer.frame = CGRect(x: padX, y: 0, width: max(0, w - padX * 2), height: hairline)
        highlightLayer.frame = CGRect(x: 2, y: 2, width: max(0, w - 4), height: max(0, h - 4))

        switch layoutMode {
        case .wideSingleLine:
            let layoutFrames = UsageRequestTableColumns.frames(for: visibleColumns, in: w)
            let labelH: CGFloat = 17
            let labelY = floor((h - labelH) / 2.0)
            for entry in layoutFrames {
                if let field = labelsByColumn[entry.column] {
                    field.frame = NSRect(x: entry.x, y: labelY, width: entry.width, height: labelH)
                }
            }

        case .compactTwoLine:
            let layoutFrames = UsageRequestTableColumns.compactFrames(in: w)
            let primaryH: CGFloat = 17
            let secondaryH: CGFloat = 14
            let lineGap: CGFloat = 3
            let topY = floor((h - (primaryH + lineGap + secondaryH)) / 2.0)
            let subY = topY + primaryH + lineGap
            for entry in layoutFrames {
                if let primary = compactPrimaryByColumn[entry.column] {
                    primary.frame = NSRect(x: entry.x, y: topY, width: entry.width, height: primaryH)
                }
                if let secondary = compactSecondaryByColumn[entry.column] {
                    secondary.frame = NSRect(x: entry.x, y: subY, width: entry.width, height: secondaryH)
                }
            }
        }

        CATransaction.commit()
    }

    private static func makeLabel(font: NSFont, alignment: NSTextAlignment) -> NSTextField {
        let field = NSTextField(labelWithString: "")
        field.font = font
        field.alignment = alignment
        field.lineBreakMode = .byTruncatingTail
        field.maximumNumberOfLines = 1
        field.isBezeled = false
        field.drawsBackground = false
        field.isEditable = false
        field.isSelectable = false
        return field
    }
}

// MARK: - Identifiers, Fonts & Dynamic Theme Palette

private extension NSUserInterfaceItemIdentifier {
    static let usageRequestColumn = NSUserInterfaceItemIdentifier("HimalayaUsageRequestColumn")
    static let usageRequestRowCell = NSUserInterfaceItemIdentifier("HimalayaUsageRequestRowCell")
}

@MainActor
private enum UsageRequestAssets {
    static let headerFont = NSFont.systemFont(ofSize: 11, weight: .medium)
    static let headerActiveFont = NSFont.systemFont(ofSize: 11, weight: .semibold)
    static let timeFont = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .regular)
    static let modelMonoFont = NSFont.monospacedSystemFont(ofSize: 11.5, weight: .medium)
    static let metricRegularFont = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .regular)
    static let metricSemiboldFont = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .semibold)
    static let costFont = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
    static let sublineFont = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .regular)
}

@MainActor
private struct UsageRequestTablePalette {
    let textPrimary: NSColor
    let textSecondary: NSColor
    let textTertiary: NSColor
    let accentText: NSColor
    let statusGreen: NSColor
    let statusAmber: NSColor
    let statusRed: NSColor
    let headerSurfaceCG: CGColor
    let borderSubtleCG: CGColor
    let hoverNeutralCG: CGColor
    let selectedNeutralCG: CGColor
    let selectedAccentCG: CGColor
    let clearCG: CGColor

    static func resolve(theme: HimalayaTheme) -> UsageRequestTablePalette {
        let isDark = theme.isDark
        let accentNS = NSColor(theme.accent)
        return UsageRequestTablePalette(
            textPrimary: NSColor(HimalayaColor.textPrimary(isDark)),
            textSecondary: NSColor(HimalayaColor.textSecondary(isDark)),
            textTertiary: NSColor(HimalayaColor.textTertiary(isDark)),
            accentText: accentNS,
            statusGreen: NSColor(HimalayaColor.statusGreen(isDark)),
            statusAmber: NSColor(HimalayaColor.statusAmber(isDark)),
            statusRed: NSColor(HimalayaColor.statusRed(isDark)),
            headerSurfaceCG: NSColor(HimalayaColor.cardSurface(isDark)).cgColor,
            borderSubtleCG: NSColor(HimalayaColor.borderSubtle(isDark)).cgColor,
            hoverNeutralCG: NSColor(HimalayaColor.hoverNeutral(isDark)).cgColor,
            selectedNeutralCG: NSColor(HimalayaColor.selectedNeutral(isDark)).cgColor,
            selectedAccentCG: accentNS.withAlphaComponent(isDark ? 0.18 : 0.11).cgColor,
            clearCG: NSColor.clear.cgColor
        )
    }

    func cacheColor(for tone: UsageCacheTone) -> NSColor {
        switch tone {
        case .warm: return statusGreen
        case .partial: return statusAmber
        case .cold: return statusRed
        case .unavailable: return textTertiary
        }
    }
}

/// Pre-resolved localized header labels and static tooltips cached once per language change
/// so scrolling AppKit cells never reallocate static `L10n` strings.
@MainActor
private struct UsageRequestTableLocalizedStrings {
    private let wideHeaderTitles: [String]
    private let compactHeaderTitles: [String]
    let unpricedShort: String
    let bufferedSpeedSuffix: String
    private let exactDecodeTooltip: String
    private let bufferedE2ETooltipNil: String
    private let bufferedE2ETooltips: [String]
    private let unmeasuredTooltips: [String]

    private static let orderedExclusionReasons: [UsageSpeedExclusionReason] = [
        .noNativeTiming,
        .missingTimingComponent,
        .tooFewOutputTokens,
        .tooShortStreamingDuration,
        .implausibleBurstSpike,
        .stalledDuration,
        .sharedGenerationTiming,
    ]

    @inline(__always)
    private static func compactIndex(for column: UsageRequestCompactColumn) -> Int {
        switch column {
        case .timeModel: return 0
        case .speed: return 1
        case .cache: return 2
        case .tokens: return 3
        case .cost: return 4
        }
    }

    @inline(__always)
    private static func exclusionReasonIndex(for reason: UsageSpeedExclusionReason) -> Int {
        switch reason {
        case .noNativeTiming: return 0
        case .missingTimingComponent: return 1
        case .tooFewOutputTokens: return 2
        case .tooShortStreamingDuration: return 3
        case .implausibleBurstSpike: return 4
        case .stalledDuration: return 5
        case .sharedGenerationTiming: return 6
        }
    }

    static func resolve(l10n: L10n) -> UsageRequestTableLocalizedStrings {
        var wideTitles = Array(repeating: "", count: UsageRequestColumnID.allCases.count)
        for col in UsageRequestColumnID.allCases {
            wideTitles[UsageRequestColumnMask.bitIndex(for: col)] = l10n.usageRequestColumnLabel(col)
        }
        var compactTitles = Array(repeating: "", count: UsageRequestCompactColumn.allCases.count)
        for col in UsageRequestCompactColumn.allCases {
            compactTitles[compactIndex(for: col)] = col.headerTitle(l10n: l10n)
        }
        let bufferedTips = orderedExclusionReasons.map { l10n.usageSpeedTooltipBufferedE2E($0) }
        let unmeasuredTips = orderedExclusionReasons.map {
            l10n.usageSpeedExclusionDetail($0, hasE2EFallback: false)
        }
        return UsageRequestTableLocalizedStrings(
            wideHeaderTitles: wideTitles,
            compactHeaderTitles: compactTitles,
            unpricedShort: l10n.usageUnpricedShort,
            bufferedSpeedSuffix: l10n.usageSpeedBufferedSuffix,
            exactDecodeTooltip: l10n.usageSpeedTooltipExactDecode,
            bufferedE2ETooltipNil: l10n.usageSpeedTooltipBufferedE2E(nil),
            bufferedE2ETooltips: bufferedTips,
            unmeasuredTooltips: unmeasuredTips
        )
    }

    @inline(__always)
    func wideHeaderTitle(for column: UsageRequestColumnID) -> String {
        wideHeaderTitles[UsageRequestColumnMask.bitIndex(for: column)]
    }

    @inline(__always)
    func compactHeaderTitle(for column: UsageRequestCompactColumn) -> String {
        compactHeaderTitles[Self.compactIndex(for: column)]
    }

    @inline(__always)
    func formatPrimarySpeed(for record: UsageRequestRecord) -> String {
        switch record.speedMeasurementKind {
        case .exactDecode:
            return UsageViewModel.formatExactSpeedInteger(record.decodeTokensPerSecond)
        case .bufferedE2E:
            return UsageViewModel.formatBufferedE2ESpeed(record.e2eTokensPerSecond, suffix: bufferedSpeedSuffix)
        case .unmeasured:
            return "—"
        }
    }

    @inline(__always)
    func speedTooltip(for record: UsageRequestRecord) -> String {
        switch record.speedMeasurementKind {
        case .exactDecode:
            return exactDecodeTooltip
        case .bufferedE2E:
            if let reason = record.speedExclusionReason {
                return bufferedE2ETooltips[Self.exclusionReasonIndex(for: reason)]
            }
            return bufferedE2ETooltipNil
        case .unmeasured:
            let reason = record.speedExclusionReason ?? .noNativeTiming
            return unmeasuredTooltips[Self.exclusionReasonIndex(for: reason)]
        }
    }
}

// MARK: - Requests Tab Container & B8 Diagnostic + 150ms Debounced Search Toolbar

/// Full-viewport Requests tab content combining the B8 single-row diagnostic/search toolbar
/// above the pure AppKit `UsageRequestTableView` virtualized list (zero horizontal scroll).
internal struct UsageRequestsTabContentView: View {
    let viewModel: UsageViewModel
    let l10n: L10n
    let isDark: Bool
    let theme: HimalayaTheme
    let isWindowActive: Bool

    @State private var tableLayoutMode: UsageRequestTableLayoutMode = .wideSingleLine

    var body: some View {
        let requests = viewModel.filteredRequests
        let totalInWindow = viewModel.heroMetrics.totalRequests
        let hasAnyInWindow = viewModel.hasRequestsInWindow
        let isFiltering = viewModel.requestQueryState.isFiltering
        let isAllTimeWindow = viewModel.timeWindowSelection == .preset(.all)
        let orderedColumns = UsageRequestTableColumns.orderedVisibleColumns(from: viewModel.visibleRequestColumns)

        VStack(alignment: .leading, spacing: 10) {
            UsageRequestToolbarView(
                viewModel: viewModel,
                l10n: l10n,
                isDark: isDark
            )

            ConcentricCard {
                if !hasAnyInWindow {
                    VStack {
                        Spacer(minLength: 0)
                        HimalayaEmptyStateView(
                            kind: .initial,
                            title: isAllTimeWindow ? l10n.usageEmptyInitialTitle : l10n.usageEmptyWindow,
                            message: l10n.usageEmptyInitialMessage,
                            actionTitle: isAllTimeWindow ? l10n.rescan : l10n.usageShowAllRange,
                            actionSystemImage: isAllTimeWindow ? "arrow.clockwise" : "calendar"
                        ) {
                            if isAllTimeWindow {
                                viewModel.manualRescan()
                            } else {
                                viewModel.resetTimeRangeFilter()
                            }
                        } icon: {
                            UsageModuleMark(size: 20, isSelected: false)
                        }
                        Spacer(minLength: 0)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .transition(.identity)
                } else {
                    VStack(alignment: .leading, spacing: 0) {
                        if requests.isEmpty && !isFiltering {
                            VStack {
                                Spacer(minLength: 0)
                                HimalayaEmptyStateView(
                                    kind: .filtered,
                                    title: l10n.usageEmptyRequestsFiltered,
                                    actionTitle: l10n.usageClearAllFilters,
                                    actionSystemImage: "line.3.horizontal.decrease.circle"
                                ) {
                                    viewModel.resetRequestFilters()
                                } icon: {
                                    UsageModuleMark(size: 20, isSelected: false)
                                }
                                Spacer(minLength: 0)
                            }
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .clipped()
                            .transition(.identity)
                        } else if requests.isEmpty {
                            Color.clear
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                                .transition(.identity)
                        } else {
                            UsageRequestTableView(
                                requests: requests,
                                dataRevision: viewModel.requestDataRevision,
                                scrollToTopToken: viewModel.requestScrollToTopToken,
                                selectedKey: viewModel.selectedRequestKey,
                                visibleColumns: viewModel.visibleRequestColumns,
                                layoutMode: tableLayoutMode,
                                activeSortKey: viewModel.requestSortKey,
                                referenceDate: viewModel.effectiveReferenceDate,
                                theme: theme,
                                isWindowActive: isWindowActive,
                                l10n: l10n,
                                onSelectSortKey: { key in
                                    viewModel.selectRequestSortKey(key)
                                },
                                onSelectRequest: { key in
                                    viewModel.selectRequestRow(key)
                                },
                                onInspectRequest: { key in
                                    viewModel.inspectRequest(key)
                                },
                                onCopySummary: { record in
                                    viewModel.copyRequestSummary(record, l10n: l10n)
                                },
                                onFilterModel: { familyID in
                                    viewModel.selectRequestModelFilter(familyID)
                                },
                                fastRowIndexLookup: { key in
                                    viewModel.fastRowIndexInFilteredRequests(for: key)
                                }
                            )
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .clipped()
                            .transition(.identity)

                            HimalayaRowDivider()

                            HStack(spacing: 8) {
                                Text(verbatim: l10n.usageRecordCountFooter(requests.count, total: totalInWindow))
                                    .font(.system(size: 11, weight: .medium))
                                    .monospacedDigit()
                                    .foregroundStyle(HimalayaColor.textTertiary(isDark))
                                Spacer(minLength: 8)
                            }
                            .padding(.horizontal, 10)
                            .padding(.top, 8)
                            .padding(.bottom, 2)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .onGeometryChange(for: UsageRequestTableLayoutMode.self) { proxy in
                        UsageRequestTableColumns.layoutMode(
                            for: orderedColumns,
                            availableWidth: proxy.size.width
                        )
                    } action: { nextMode in
                        if tableLayoutMode != nextMode {
                            tableLayoutMode = nextMode
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .transaction(value: viewModel.requestDataRevision) { transaction in
            transaction.animation = nil
            transaction.disablesAnimations = true
        }
        .transaction(value: hasAnyInWindow) { transaction in
            transaction.animation = nil
            transaction.disablesAnimations = true
        }
    }
}

/// Single-row (with deterministic 2-row narrow fallback via `UsageTabToolbarLayoutMachine`)
/// B8 diagnostic segmented filter + 150ms debounced search bar + optional heatmap drill return button.
internal struct UsageRequestToolbarView: View {
    let viewModel: UsageViewModel
    let l10n: L10n
    let isDark: Bool

    @State private var toolbarLayout: UsageTabToolbarLayoutMachine = .unmeasured
    @State private var filterWrapLayout: UsageHeroGridLayoutMachine = .unmeasured

    var body: some View {
        let selectedFilter = viewModel.requestDiagnosticFilter
        let drillState = viewModel.heatmapDrillState
        let isFilterWrapped = filterWrapLayout.isTwoByTwo
        let selectFilter: @MainActor @Sendable (UsageRequestDiagnosticFilter) -> Void = { filter in
            viewModel.selectRequestDiagnosticFilter(filter)
        }

        ZStack(alignment: .leading) {
            if toolbarLayout.isTwoRows {
                VStack(alignment: .leading, spacing: 8) {
                    if isFilterWrapped {
                        VStack(alignment: .leading, spacing: 6) {
                            if case .active(let filter, let returnTab) = drillState {
                                UsageHeatmapDrillReturnButton(
                                    title: l10n.usageDetailBackButtonLabel(returnTab),
                                    helpText: l10n.usageHeatmapDrillChipLabel(filter),
                                    isDark: isDark
                                ) {
                                    viewModel.returnFromHeatmapDrill()
                                }
                            }

                            UsageRequestDiagnosticFilterStripView(
                                selectedFilter: selectedFilter,
                                isWrapped: true,
                                l10n: l10n,
                                isDark: isDark,
                                onSelect: selectFilter
                            )
                        }
                    } else {
                        HStack(spacing: 8) {
                            if case .active(let filter, let returnTab) = drillState {
                                UsageHeatmapDrillReturnButton(
                                    title: l10n.usageDetailBackButtonLabel(returnTab),
                                    helpText: l10n.usageHeatmapDrillChipLabel(filter),
                                    isDark: isDark
                                ) {
                                    viewModel.returnFromHeatmapDrill()
                                }
                            }

                            UsageRequestDiagnosticFilterStripView(
                                selectedFilter: selectedFilter,
                                isWrapped: false,
                                l10n: l10n,
                                isDark: isDark,
                                onSelect: selectFilter
                            )

                            Spacer(minLength: 0)
                        }
                    }

                    UsageRequestDebouncedSearchField(
                        viewModel: viewModel,
                        l10n: l10n,
                        isDark: isDark
                    )
                    .frame(minWidth: 0, maxWidth: .infinity)
                }
            } else {
                HStack(spacing: 8) {
                    if case .active(let filter, let returnTab) = drillState {
                        UsageHeatmapDrillReturnButton(
                            title: l10n.usageDetailBackButtonLabel(returnTab),
                            helpText: l10n.usageHeatmapDrillChipLabel(filter),
                            isDark: isDark
                        ) {
                            viewModel.returnFromHeatmapDrill()
                        }
                    }

                    UsageRequestDiagnosticFilterStripView(
                        selectedFilter: selectedFilter,
                        isWrapped: false,
                        l10n: l10n,
                        isDark: isDark,
                        onSelect: selectFilter
                    )

                    Spacer(minLength: 8)

                    UsageRequestDebouncedSearchField(
                        viewModel: viewModel,
                        l10n: l10n,
                        isDark: isDark
                    )
                    .frame(minWidth: 160, maxWidth: 248)
                }
            }
        }
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        .background(
            Color.clear
                .onGeometryChange(for: CGFloat.self) { proxy in
                    proxy.size.width
                } action: { width in
                    guard width > 0 else { return }
                    let next = UsageTabToolbarLayoutMachine.next(from: toolbarLayout, width: Double(width))
                    if toolbarLayout != next {
                        toolbarLayout = next
                    }
                    let nextWrap = UsageHeroGridLayoutMachine.next(from: filterWrapLayout, width: Double(width))
                    if filterWrapLayout != nextWrap {
                        filterWrapLayout = nextWrap
                    }
                }
        )
    }
}

private struct UsageRequestDiagnosticFilterOption: Identifiable, Sendable, Equatable {
    let filter: UsageRequestDiagnosticFilter
    let title: String
    let helpText: String

    var id: UsageRequestDiagnosticFilter { filter }
}

private struct UsageRequestDiagnosticFilterStripView: View {
    let selectedFilter: UsageRequestDiagnosticFilter
    let isWrapped: Bool
    let l10n: L10n
    let isDark: Bool
    let onSelect: @MainActor @Sendable (UsageRequestDiagnosticFilter) -> Void

    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    var body: some View {
        let increasedContrast = colorSchemeContrast == .increased
        let trackShape = RoundedRectangle(cornerRadius: HimalayaRadius.control, style: .continuous)
        let options: [UsageRequestDiagnosticFilterOption] = UsageRequestDiagnosticFilter.allCases.map { filter in
            UsageRequestDiagnosticFilterOption(
                filter: filter,
                title: l10n.usageRequestDiagnosticFilterLabel(filter),
                helpText: l10n.usageRequestDiagnosticFilterHelp(filter)
            )
        }

        if isWrapped {
            let firstRow = Array(options.prefix(3))
            let secondRow = Array(options.dropFirst(3))
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 2) {
                    ForEach(firstRow) { @Sendable option in
                        UsageRequestDiagnosticFilterOptionButton(
                            filter: option.filter,
                            title: option.title,
                            helpText: option.helpText,
                            isSelected: selectedFilter == option.filter,
                            isDark: isDark,
                            onSelect: onSelect
                        )
                    }
                }
                if !secondRow.isEmpty {
                    HStack(spacing: 2) {
                        ForEach(secondRow) { @Sendable option in
                            UsageRequestDiagnosticFilterOptionButton(
                                filter: option.filter,
                                title: option.title,
                                helpText: option.helpText,
                                isSelected: selectedFilter == option.filter,
                                isDark: isDark,
                                onSelect: onSelect
                            )
                        }
                    }
                }
            }
            .padding(2)
            .background(HimalayaColor.segmentedTrack(isDark), in: trackShape)
            .overlay(
                trackShape.strokeBorder(
                    HimalayaColor.borderSubtle(isDark, increasedContrast: increasedContrast),
                    lineWidth: 1
                )
            )
        } else {
            HStack(spacing: 2) {
                ForEach(options) { @Sendable option in
                    UsageRequestDiagnosticFilterOptionButton(
                        filter: option.filter,
                        title: option.title,
                        helpText: option.helpText,
                        isSelected: selectedFilter == option.filter,
                        isDark: isDark,
                        onSelect: onSelect
                    )
                }
            }
            .padding(2)
            .frame(height: HimalayaControlHeight.standard)
            .background(HimalayaColor.segmentedTrack(isDark), in: trackShape)
            .overlay(
                trackShape.strokeBorder(
                    HimalayaColor.borderSubtle(isDark, increasedContrast: increasedContrast),
                    lineWidth: 1
                )
            )
        }
    }
}

private struct UsageRequestDiagnosticFilterOptionButton: View {
    let filter: UsageRequestDiagnosticFilter
    let title: String
    let helpText: String
    let isSelected: Bool
    let isDark: Bool
    let onSelect: @MainActor @Sendable (UsageRequestDiagnosticFilter) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false
    @State private var isKeyboardFocused = false
    @FocusState private var isFocused: Bool

    nonisolated init(
        filter: UsageRequestDiagnosticFilter,
        title: String,
        helpText: String,
        isSelected: Bool,
        isDark: Bool,
        onSelect: @escaping @MainActor @Sendable (UsageRequestDiagnosticFilter) -> Void
    ) {
        self.filter = filter
        self.title = title
        self.helpText = helpText
        self.isSelected = isSelected
        self.isDark = isDark
        self.onSelect = onSelect
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
        let bgColor: Color = if isSelected {
            HimalayaColor.cardSurface(isDark)
        } else if isHovered {
            HimalayaColor.hoverNeutral(isDark)
        } else {
            Color.clear
        }

        Button {
            HimalayaHaptics.snap()
            onSelect(filter)
        } label: {
            Text(verbatim: title)
                .font(.system(size: 11.5, weight: isSelected ? .semibold : .medium))
                .foregroundStyle(
                    isSelected
                        ? HimalayaColor.textPrimary(isDark)
                        : HimalayaColor.textSecondary(isDark)
                )
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .padding(.horizontal, 8)
                .frame(height: 28)
                .background(bgColor, in: shape)
                .overlay(HimalayaFocusRing(shape: shape, isVisible: isKeyboardFocused))
                .frame(minHeight: HimalayaHitTarget.minimum)
                .contentShape(Rectangle())
        }
        .buttonStyle(HimalayaPressButtonStyle())
        .focusEffectDisabled()
        .focused($isFocused)
        .help(helpText)
        .accessibilityLabel(title)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: isSelected)
        .onHover { isHovered = $0 }
        .onChange(of: isFocused) { _, focused in
            isKeyboardFocused = focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()
        }
    }
}

private struct UsageHeatmapDrillReturnButton: View {
    let title: String
    let helpText: String
    let isDark: Bool
    let action: @MainActor () -> Void

    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false
    @State private var isKeyboardFocused = false
    @FocusState private var isFocused: Bool

    var body: some View {
        let increasedContrast = colorSchemeContrast == .increased
        let shape = RoundedRectangle(cornerRadius: HimalayaRadius.control, style: .continuous)

        Button {
            HimalayaHaptics.snap()
            action()
        } label: {
            HStack(spacing: 4) {
                HimalayaIcon("chevron.left", size: 10)
                    .foregroundStyle(HimalayaColor.textSecondary(isDark))
                Text(verbatim: title)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(HimalayaColor.textPrimary(isDark))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .padding(.horizontal, 9)
            .frame(height: HimalayaControlHeight.standard)
            .background(
                isHovered
                    ? HimalayaColor.controlSurfaceHover(isDark)
                    : HimalayaColor.controlSurface(isDark),
                in: shape
            )
            .overlay(
                ZStack {
                    shape.strokeBorder(
                        HimalayaColor.borderControl(isDark, increasedContrast: increasedContrast),
                        lineWidth: 1
                    )
                    HimalayaFocusRing(shape: shape, isVisible: isKeyboardFocused)
                }
            )
            .frame(minHeight: HimalayaHitTarget.minimum)
            .contentShape(Rectangle())
        }
        .buttonStyle(HimalayaPressButtonStyle())
        .focusEffectDisabled()
        .focused($isFocused)
        .help(helpText)
        .accessibilityLabel(title)
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: isHovered)
        .onHover { isHovered = $0 }
        .onChange(of: isFocused) { _, focused in
            isKeyboardFocused = focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()
        }
    }
}

/// 150ms debounced request search input bound to `UsageViewModel.searchQueryText` / `isSearchPending`.
private struct UsageRequestDebouncedSearchField: View {
    let viewModel: UsageViewModel
    let l10n: L10n
    let isDark: Bool

    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @State private var draftText: String = ""
    @FocusState private var isSearchFocused: Bool

    var body: some View {
        let increasedContrast = colorSchemeContrast == .increased
        let shape = RoundedRectangle(cornerRadius: HimalayaRadius.control, style: .continuous)
        let hasText = !draftText.isEmpty
        let isPending = viewModel.isSearchPending

        HStack(spacing: 0) {
            LeadingIndicatorSlot(
                idleContent: .symbol(
                    name: "magnifyingglass",
                    size: 11.5,
                    color: HimalayaColor.textTertiary(isDark)
                ),
                isLoading: isPending,
                isConfirmed: false,
                checkmarkSize: 11.5,
                checkmarkColor: HimalayaColor.statusGreen(isDark),
                spinnerTint: HimalayaColor.textSecondary(isDark),
                trailingSpacing: 6
            )

            TextField(l10n.usageRequestSearchPlaceholder, text: $draftText)
                .textFieldStyle(.plain)
                .font(.system(size: 12, weight: .regular))
                .foregroundStyle(HimalayaColor.textPrimary(isDark))
                .autocorrectionDisabled(true)
                .focused($isSearchFocused)
                .padding(.trailing, hasText ? 24 : 0)
                .onSubmit {
                    viewModel.submitRequestSearchImmediately(draftText)
                }
                .onKeyPress(.escape) {
                    handleEscape()
                }
                .onExitCommand {
                    _ = handleEscape()
                }
        }
        .padding(.leading, 9)
        .padding(.trailing, 8)
        .frame(height: HimalayaControlHeight.standard)
        .background(HimalayaColor.inputSurface(isDark), in: shape)
        .overlay(
            ZStack {
                shape.strokeBorder(
                    HimalayaColor.borderControl(isDark, increasedContrast: increasedContrast),
                    lineWidth: 1
                )
                HimalayaFocusRing(shape: shape, isVisible: isSearchFocused)
            }
        )
        .overlay(alignment: .trailing) {
            if hasText {
                UsageRequestSearchClearButton(
                    helpText: l10n.usageRequestSearchClearHelp,
                    isDark: isDark
                ) {
                    draftText = ""
                    viewModel.clearRequestSearch()
                }
                .padding(.trailing, 4)
            }
        }
        .onAppear {
            if draftText != viewModel.searchQueryText {
                draftText = viewModel.searchQueryText
            }
        }
        .onChange(of: draftText) { _, newValue in
            if newValue != viewModel.searchQueryText {
                viewModel.updateRequestSearchQuery(newValue)
            }
        }
        .onChange(of: viewModel.searchQueryText) { _, externalValue in
            if draftText != externalValue {
                draftText = externalValue
            }
        }
    }

    private func handleEscape() -> KeyPress.Result {
        guard HimalayaKeyboardSafety.canHandleCustomKeyEvent(), isSearchFocused else {
            return .ignored
        }
        if !draftText.isEmpty {
            draftText = ""
            viewModel.clearRequestSearch()
            return .handled
        }
        isSearchFocused = false
        NSApp?.keyWindow?.makeFirstResponder(nil)
        return .handled
    }
}

private struct UsageRequestSearchClearButton: View {
    let helpText: String
    let isDark: Bool
    let action: @MainActor () -> Void

    @State private var isHovered = false
    @State private var isKeyboardFocused = false
    @FocusState private var isFocused: Bool

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 5, style: .continuous)

        Button {
            HimalayaHaptics.snap()
            action()
        } label: {
            HimalayaIcon("xmark.circle.fill", size: 12)
                .foregroundStyle(
                    isHovered
                        ? HimalayaColor.textSecondary(isDark)
                        : HimalayaColor.textTertiary(isDark)
                )
                .frame(width: 24, height: 24)
                .overlay(HimalayaFocusRing(shape: shape, isVisible: isKeyboardFocused))
                .frame(minHeight: HimalayaHitTarget.minimum)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .focused($isFocused)
        .help(helpText)
        .accessibilityLabel(helpText)
        .onHover { isHovered = $0 }
        .onChange(of: isFocused) { _, focused in
            isKeyboardFocused = focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()
        }
    }
}
