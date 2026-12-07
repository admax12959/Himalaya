import AppKit
import Foundation
import HimalayaCore
import HimalayaDesign
import QuartzCore
import SwiftUI

/// Compact `UInt16` bitmask of visible `UsageRequestColumnID`s for O(1) checks in AppKit hot paths.
public struct UsageRequestColumnMask: OptionSet, Sendable, Equatable, Hashable {
    public var rawValue: UInt16
    public nonisolated init(rawValue: UInt16) { self.rawValue = rawValue }

    @inline(__always)
    public nonisolated static func bitIndex(for column: UsageRequestColumnID) -> Int {
        switch column {
        case .time: 0; case .model: 1; case .cost: 2; case .freshInput: 3; case .output: 4
        case .cacheRead: 5; case .cacheWrite: 6; case .hitRate: 7; case .speed: 8; case .firstToken: 9; case .duration: 10
        }
    }

    @inline(__always)
    public nonisolated static func bit(for column: UsageRequestColumnID) -> UsageRequestColumnMask {
        let idx = bitIndex(for: column)
        precondition(idx >= 0 && idx < UInt16.bitWidth, "UsageRequestColumnID exceeds UInt16 bitmask capacity")
        return UsageRequestColumnMask(rawValue: UInt16(1) &<< idx)
    }

    public nonisolated static let all = UsageRequestColumnMask(columns: UsageRequestColumnID.allCases)

    public nonisolated init<S: Sequence>(columns: S) where S.Element == UsageRequestColumnID {
        precondition(UsageRequestColumnID.allCases.count <= UInt16.bitWidth, "UsageRequestColumnID.allCases.count must be <= 16")
        self.rawValue = columns.reduce(UInt16(0)) { $0 | (UInt16(1) &<< Self.bitIndex(for: $1)) }
    }

    @inline(__always) public nonisolated func contains(_ column: UsageRequestColumnID) -> Bool { (rawValue & (UInt16(1) &<< Self.bitIndex(for: column))) != 0 }
    @inline(__always) public nonisolated mutating func insert(_ column: UsageRequestColumnID) { rawValue |= UInt16(1) &<< Self.bitIndex(for: column) }
    @inline(__always) public nonisolated mutating func remove(_ column: UsageRequestColumnID) { rawValue &= ~(UInt16(1) &<< Self.bitIndex(for: column)) }
}

/// Explicit layout state machine for `UsageRequestTableView` (zero loose booleans, zero horizontal scrolling).
enum UsageRequestTableLayoutMode: Equatable, Sendable {
    case wideSingleLine, compactTwoLine
    nonisolated var rowHeight: CGFloat { self == .wideSingleLine ? UsageRequestTableColumns.singleLineRowHeight : UsageRequestTableColumns.twoLineRowHeight }
}

/// Five semantic columns used in `.compactTwoLine` mode so zero metrics are lost or clipped on narrow windows.
enum UsageRequestCompactColumn: Int, CaseIterable, Equatable, Sendable {
    case timeModel = 0, speed, cache, tokens, cost
    var alignment: NSTextAlignment { self == .timeModel ? .left : .right }
    var sortKey: UsageRequestSortKey? {
        switch self {
        case .timeModel: .timeDescending; case .speed: .estimatedSpeedDescending
        case .cache: .cacheHitRateDescending; case .tokens: nil; case .cost: .costDescending
        }
    }
    func headerTitle(l10n: L10n) -> String {
        switch self {
        case .timeModel: l10n.usageColTimeModel; case .speed: l10n.usageColSpeedShort
        case .cache: l10n.usageColCache; case .tokens: l10n.usageCompactColInputOutput
        case .cost: l10n.usageRequestColumnLabel(.cost)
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
    private nonisolated static let minWidths: [CGFloat] = [76, 146, 62, 60, 50, 58, 62, 54, 90, 48, 52]

    nonisolated static func minWidth(for column: UsageRequestColumnID) -> CGFloat { minWidths[UsageRequestColumnMask.bitIndex(for: column)] }
    static func alignment(for column: UsageRequestColumnID) -> NSTextAlignment { (column == .time || column == .model) ? .left : .right }
    static func sortKey(for column: UsageRequestColumnID) -> UsageRequestSortKey? {
        switch column {
        case .time: .timeDescending; case .cost: .costDescending; case .hitRate: .cacheHitRateDescending
        case .speed: .estimatedSpeedDescending; case .firstToken: .ttftAscending; case .duration: .durationDescending
        default: nil
        }
    }

    nonisolated static func orderedVisibleColumns(from visible: Set<UsageRequestColumnID>) -> [UsageRequestColumnID] {
        UsageRequestColumnID.allCases.filter { !$0.isToggleable || visible.contains($0) }
    }

    nonisolated static func minimumTotalWidth(for columns: [UsageRequestColumnID]) -> CGFloat {
        guard !columns.isEmpty else { return 320 }
        return columns.reduce(CGFloat(0)) { $0 + minWidth(for: $1) } + CGFloat(max(0, columns.count - 1)) * columnGap + rowHorizontalPadding * 2
    }

    nonisolated static func layoutMode(for columns: [UsageRequestColumnID], availableWidth: CGFloat) -> UsageRequestTableLayoutMode {
        (availableWidth > 1 && availableWidth < minimumTotalWidth(for: columns)) ? .compactTwoLine : .wideSingleLine
    }

    static func frames(for columns: [UsageRequestColumnID], in totalWidth: CGFloat) -> [(column: UsageRequestColumnID, x: CGFloat, width: CGFloat)] {
        let extra = max(0, totalWidth - minimumTotalWidth(for: columns))
        var cursorX = rowHorizontalPadding
        return columns.map { col in
            let w = minWidth(for: col) + (col == .model ? extra : 0)
            defer { cursorX += w + columnGap }
            return (col, cursorX, w)
        }
    }

    static func compactFrames(in totalWidth: CGFloat) -> [(column: UsageRequestCompactColumn, x: CGFloat, width: CGFloat)] {
        let padX: CGFloat = totalWidth < 420 ? 6 : rowHorizontalPadding, gap: CGFloat = totalWidth < 420 ? 4 : columnGap
        let usable = max(120, totalWidth - padX * 2 - gap * 4)
        let idealFixedSum: CGFloat = 84 + 70 + 94 + 68
        let widths: [(UsageRequestCompactColumn, CGFloat)]
        if usable >= idealFixedSum + 112 {
            widths = [(.timeModel, usable - idealFixedSum), (.speed, 84), (.cache, 70), (.tokens, 94), (.cost, 68)]
        } else {
            let s = max(100, usable - max(84, floor(usable * 0.30))) / idealFixedSum
            let sw = floor(84 * s), cw = floor(70 * s), tw = floor(94 * s), costW = floor(68 * s)
            widths = [(.timeModel, max(60, usable - (sw + cw + tw + costW))), (.speed, sw), (.cache, cw), (.tokens, tw), (.cost, costW)]
        }
        var cursorX = padX
        return widths.map { col, w in defer { cursorX += w + gap }; return (col, cursorX, w) }
    }
}

/// Native AppKit `NSScrollView` + `NSTableView` virtualized per-request telemetry table (zero horizontal scroll).
/// Uses zero-copy `requestCount` + `recordAtRow` lookup so only visible ~25 viewport rows are ever formatted.
struct UsageRequestTableView: NSViewRepresentable {
    let requestCount: Int
    let recordAtRow: @MainActor (Int) -> UsageRequestRecord?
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

    func makeCoordinator() -> Coordinator { Coordinator(props: self) }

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

        let tableView = UsageRequestNSTableView(frame: scrollView.bounds)
        tableView.identifier = NSUserInterfaceItemIdentifier("usage.requests.tableView")
        tableView.style = .plain; tableView.backgroundColor = .clear; tableView.selectionHighlightStyle = .none
        tableView.intercellSpacing = .zero; tableView.usesAutomaticRowHeights = false; tableView.rowSizeStyle = .custom
        tableView.rowHeight = layoutMode.rowHeight; tableView.columnAutoresizingStyle = .noColumnAutoresizing
        tableView.allowsMultipleSelection = false; tableView.allowsEmptySelection = true
        tableView.allowsColumnReordering = false; tableView.allowsColumnResizing = false; tableView.allowsColumnSelection = false
        tableView.usesAlternatingRowBackgroundColors = false; tableView.gridStyleMask = []; tableView.focusRingType = .none

        let initialWidth = max(320, scrollView.contentSize.width)
        let headerView = UsageRequestTableHeaderView(frame: NSRect(x: 0, y: 0, width: initialWidth, height: UsageRequestTableColumns.headerHeight))
        let coordinator = context.coordinator
        headerView.onSelectSortKey = { [weak coordinator] in coordinator?.handleHeaderSortClick($0) }
        tableView.headerView = headerView

        let column = NSTableColumn(identifier: .usageRequestColumn)
        column.resizingMask = []; column.isEditable = false; column.minWidth = 240; column.width = initialWidth
        tableView.addTableColumn(column)

        tableView.dataSource = coordinator; tableView.delegate = coordinator
        tableView.target = coordinator; tableView.action = #selector(Coordinator.handleRowClick(_:))
        tableView.onInspectSelectedRow = { [weak coordinator] in coordinator?.inspectSelectedRow() }
        tableView.onCopySelectedRow = { [weak coordinator] in coordinator?.copySelectedRow() }
        tableView.onHoverRowChanged = { [weak coordinator] in coordinator?.handleHoverRowChanged(from: $0, to: $1) }
        tableView.contextMenuProvider = { [weak coordinator] in coordinator?.makeContextMenu(forRow: $0) }

        scrollView.documentView = tableView
        coordinator.attach(scrollView: scrollView, tableView: tableView, headerView: headerView)
        coordinator.configureHeaderAndInitialLoad(tableView: tableView, scrollView: scrollView)
        return scrollView
    }

    func updateNSView(_ scrollView: UsageRequestScrollView, context: Context) {
        context.coordinator.update(from: self, scrollView: scrollView)
    }

    @MainActor
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        private var props: UsageRequestTableView
        private var orderedColumns: [UsageRequestColumnID]
        private var visibleColumnMask: UsageRequestColumnMask
        private var referenceLocalYear: Int32
        private var referenceLocalYearDay: Int32
        private var localizedStrings: UsageRequestTableLocalizedStrings
        private var currentPalette: UsageRequestTablePalette
        private weak var scrollView: UsageRequestScrollView?
        private weak var tableView: UsageRequestNSTableView?
        private weak var headerView: UsageRequestTableHeaderView?
        private var lastSelectedRow: Int = -1
        private var isSyncingSelection = false
        private var contextMenuRow: Int = -1

        init(props: UsageRequestTableView) {
            self.props = props
            let ordered = UsageRequestTableColumns.orderedVisibleColumns(from: props.visibleColumns)
            self.orderedColumns = ordered
            self.visibleColumnMask = UsageRequestColumnMask(columns: ordered)
            let localRef = UsageViewModel.localYearAndDay(for: props.referenceDate)
            self.referenceLocalYear = localRef.year
            self.referenceLocalYearDay = localRef.yearDay
            self.localizedStrings = UsageRequestTableLocalizedStrings.resolve(l10n: props.l10n)
            self.currentPalette = UsageRequestTablePalette.resolve(theme: props.theme)
        }

        fileprivate func attach(scrollView: UsageRequestScrollView, tableView: UsageRequestNSTableView, headerView: UsageRequestTableHeaderView) {
            self.scrollView = scrollView; self.tableView = tableView; self.headerView = headerView
        }

        fileprivate func configureHeaderAndInitialLoad(tableView: UsageRequestNSTableView, scrollView: UsageRequestScrollView) {
            headerView?.configure(
                layoutMode: props.layoutMode, columns: orderedColumns, visibleColumnMask: visibleColumnMask,
                activeSortKey: props.activeSortKey, strings: localizedStrings, palette: currentPalette
            )
            tableView.reloadData()
            scrollView.syncColumnWidthIfNeeded()
            if let key = props.selectedKey, let idx = findRowIndex(for: key) {
                applyProgrammaticSelection(row: idx, tableView: tableView)
            }
        }

        private func record(at row: Int) -> UsageRequestRecord? {
            (row >= 0 && row < props.requestCount) ? props.recordAtRow(row) : nil
        }

        func handleHeaderSortClick(_ key: UsageRequestSortKey) { props.onSelectSortKey(key) }

        func update(from next: UsageRequestTableView, scrollView: UsageRequestScrollView) {
            let prev = props
            let dataChanged = next.dataRevision != prev.dataRevision || next.requestCount != prev.requestCount
            let scrollReset = next.scrollToTopToken != prev.scrollToTopToken
            let columnsChanged = next.visibleColumns != prev.visibleColumns
            let layoutChanged = next.layoutMode != prev.layoutMode
            let sortChanged = next.activeSortKey != prev.activeSortKey
            let themeChanged = next.theme != prev.theme
            let activeChanged = next.isWindowActive != prev.isWindowActive
            let langChanged = next.l10n.lang != prev.l10n.lang
            let selectionChanged = next.selectedKey != prev.selectedKey
            let refDateChanged = abs(next.referenceDate.timeIntervalSince(prev.referenceDate)) >= 1.0
            props = next

            if refDateChanged {
                let localRef = UsageViewModel.localYearAndDay(for: next.referenceDate)
                referenceLocalYear = localRef.year; referenceLocalYearDay = localRef.yearDay
            }
            if columnsChanged {
                orderedColumns = UsageRequestTableColumns.orderedVisibleColumns(from: next.visibleColumns)
                visibleColumnMask = UsageRequestColumnMask(columns: orderedColumns)
            }
            if langChanged { localizedStrings = UsageRequestTableLocalizedStrings.resolve(l10n: next.l10n) }
            if themeChanged {
                currentPalette = UsageRequestTablePalette.resolve(theme: next.theme)
                scrollView.appearance = NSAppearance(named: next.theme.isDark ? .darkAqua : .aqua)
            }
            HimalayaOverlayScroller.enforce(on: scrollView, hidden: false)

            if columnsChanged || layoutChanged || sortChanged || themeChanged || langChanged {
                headerView?.configure(
                    layoutMode: next.layoutMode, columns: orderedColumns, visibleColumnMask: visibleColumnMask,
                    activeSortKey: next.activeSortKey, strings: localizedStrings, palette: currentPalette
                )
            }

            guard let tableView else { return }
            if layoutChanged { tableView.rowHeight = next.layoutMode.rowHeight }

            if dataChanged || layoutChanged {
                if dataChanged { tableView.resetHoveredRow() }
                CATransaction.begin(); CATransaction.setDisableActions(true)
                tableView.reloadData()
                CATransaction.commit()
                applyProgrammaticSelection(row: next.selectedKey.flatMap(findRowIndex(for:)) ?? -1, tableView: tableView)
            } else if columnsChanged || themeChanged || activeChanged || langChanged {
                refreshVisibleCells(in: tableView)
            } else if selectionChanged {
                applyProgrammaticSelection(row: next.selectedKey.flatMap(findRowIndex(for:)) ?? -1, tableView: tableView)
            }

            if scrollReset {
                scrollView.contentView.scroll(to: .zero)
                scrollView.reflectScrolledClipView(scrollView.contentView)
            }
            scrollView.syncColumnWidthIfNeeded()
        }

        func numberOfRows(in tableView: NSTableView) -> Int { props.requestCount }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            guard let rec = record(at: row) else { return nil }
            let cell = (tableView.makeView(withIdentifier: .usageRequestRowCell, owner: self) as? UsageRequestCellView) ?? {
                let c = UsageRequestCellView(); c.identifier = .usageRequestRowCell; return c
            }()
            configure(cell: cell, record: rec, at: row, in: tableView)
            return cell
        }

        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !isSyncingSelection, let tableView else { return }
            let prevRow = lastSelectedRow, newRow = tableView.selectedRow
            lastSelectedRow = newRow
            if prevRow >= 0, prevRow < props.requestCount { refreshRowStyle(prevRow, in: tableView) }
            if let rec = record(at: newRow) {
                refreshRowStyle(newRow, in: tableView)
                props.onSelectRequest(rec.turnKey)
            } else {
                props.onSelectRequest(nil)
            }
        }

        @objc func handleRowClick(_ sender: Any?) {
            guard let tableView, let rec = record(at: tableView.clickedRow) else { return }
            props.onInspectRequest(rec.turnKey)
        }
        func inspectSelectedRow() { if let tv = tableView, let rec = record(at: tv.selectedRow) { props.onInspectRequest(rec.turnKey) } }
        func copySelectedRow() { if let tv = tableView, let rec = record(at: tv.selectedRow) { props.onCopySummary(rec) } }

        func handleHoverRowChanged(from oldRow: Int, to newRow: Int) {
            guard let tableView else { return }
            if oldRow >= 0, oldRow < props.requestCount { refreshRowStyle(oldRow, in: tableView) }
            if newRow >= 0, newRow < props.requestCount { refreshRowStyle(newRow, in: tableView) }
        }

        func makeContextMenu(forRow row: Int) -> NSMenu? {
            guard row >= 0, row < props.requestCount else { return nil }
            contextMenuRow = row
            let menu = NSMenu(title: "")
            for (title, sel) in [
                (props.l10n.usageContextInspectDetail, #selector(contextInspectRow) as Selector?),
                (props.l10n.usageContextCopySummary, #selector(contextCopyRowSummary)),
                ("", nil),
                (props.l10n.usageContextFilterModel, #selector(contextFilterRowModel))
            ] {
                if let sel { let item = NSMenuItem(title: title, action: sel, keyEquivalent: ""); item.target = self; menu.addItem(item) }
                else { menu.addItem(.separator()) }
            }
            return menu
        }

        @objc private func contextInspectRow() { if let rec = record(at: contextMenuRow) { props.onInspectRequest(rec.turnKey) } }
        @objc private func contextCopyRowSummary() { if let rec = record(at: contextMenuRow) { props.onCopySummary(rec) } }
        @objc private func contextFilterRowModel() { if let rec = record(at: contextMenuRow) { props.onFilterModel(rec.canonicalFamilyID) } }

        private func findRowIndex(for key: TurnKey) -> Int? {
            if let rec = record(at: lastSelectedRow), rec.turnKey == key { return lastSelectedRow }
            if let fastIdx = props.fastRowIndexLookup?(key), let rec = record(at: fastIdx), rec.turnKey == key { return fastIdx }
            for i in 0..<props.requestCount where props.recordAtRow(i)?.turnKey == key { return i }
            return nil
        }

        private func applyProgrammaticSelection(row: Int, tableView: UsageRequestNSTableView) {
            let prev = lastSelectedRow
            if row < 0 && prev < 0 && tableView.selectedRow < 0 { return }
            isSyncingSelection = true
            if row >= 0, row < props.requestCount {
                tableView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false); lastSelectedRow = row
            } else {
                tableView.deselectAll(nil); lastSelectedRow = -1
            }
            isSyncingSelection = false
            if prev >= 0, prev < props.requestCount { refreshRowStyle(prev, in: tableView) }
            if row >= 0, row < props.requestCount { refreshRowStyle(row, in: tableView) }
        }

        private func refreshVisibleCells(in tableView: UsageRequestNSTableView) {
            let range = tableView.rows(in: tableView.visibleRect)
            guard range.length > 0 else { return }
            for row in range.location..<min(props.requestCount, range.location + range.length) {
                if let cell = tableView.view(atColumn: 0, row: row, makeIfNecessary: false) as? UsageRequestCellView,
                   let rec = record(at: row) {
                    configure(cell: cell, record: rec, at: row, in: tableView)
                }
            }
        }

        private func refreshRowStyle(_ row: Int, in tableView: UsageRequestNSTableView) {
            guard let cell = tableView.view(atColumn: 0, row: row, makeIfNecessary: false) as? UsageRequestCellView else { return }
            cell.updateHighlight(isSelected: tableView.selectedRow == row, isHovered: tableView.hoveredRow == row, isWindowActive: props.isWindowActive, palette: currentPalette)
        }

        private func configure(cell: UsageRequestCellView, record: UsageRequestRecord, at row: Int, in tableView: NSTableView) {
            cell.configure(
                record: record, layoutMode: props.layoutMode, columns: orderedColumns, visibleColumnMask: visibleColumnMask,
                showTopDivider: row > 0, referenceLocalYear: referenceLocalYear, referenceLocalYearDay: referenceLocalYearDay,
                l10n: props.l10n, strings: localizedStrings, palette: currentPalette,
                isSelected: tableView.selectedRow == row, isHovered: (tableView as? UsageRequestNSTableView)?.hoveredRow == row,
                isWindowActive: props.isWindowActive
            )
        }
    }
}

// MARK: - AppKit Scroll, Sticky Header & Table Subclasses

@MainActor
final class UsageRequestScrollView: NSScrollView {
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); HimalayaOverlayScroller.enforce(on: self, hidden: false) }
    override func layout() { super.layout(); HimalayaOverlayScroller.enforce(on: self, hidden: false); syncColumnWidthIfNeeded() }

    func syncColumnWidthIfNeeded() {
        guard let tv = documentView as? NSTableView, let col = tv.tableColumns.first, contentSize.width > 1 else { return }
        let w = contentSize.width
        if abs(col.width - w) > 0.5 || abs(tv.frame.size.width - w) > 0.5 {
            col.width = w; tv.frame.size.width = w
            if let h = tv.headerView { h.frame.size.width = w; h.needsLayout = true }
        }
    }
}

@MainActor
private final class UsageRequestTableHeaderView: NSTableHeaderView {
    var onSelectSortKey: (@MainActor (UsageRequestSortKey) -> Void)?
    private var layoutMode: UsageRequestTableLayoutMode = .wideSingleLine
    private var columns: [UsageRequestColumnID] = []
    private var activeSortKey: UsageRequestSortKey = .timeDescending
    private var labelsByColumn: [UsageRequestColumnID: NSTextField] = [:]
    private var compactLabels: [UsageRequestCompactColumn: NSTextField] = [:]
    private let bottomDividerLayer = CALayer()
    private var columnHitRects: [(UsageRequestSortKey, NSRect)] = []

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true; layer?.addSublayer(bottomDividerLayer)
        for col in UsageRequestColumnID.allCases {
            let f = UsageRequestAssets.makeLabel(font: UsageRequestAssets.headerFont, alignment: UsageRequestTableColumns.alignment(for: col))
            addSubview(f); labelsByColumn[col] = f
        }
        for col in UsageRequestCompactColumn.allCases {
            let f = UsageRequestAssets.makeLabel(font: UsageRequestAssets.headerFont, alignment: col.alignment)
            f.isHidden = true; addSubview(f); compactLabels[col] = f
        }
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override var isFlipped: Bool { true }
    override func draw(_ dirtyRect: NSRect) {}

    func configure(
        layoutMode: UsageRequestTableLayoutMode, columns: [UsageRequestColumnID], visibleColumnMask: UsageRequestColumnMask,
        activeSortKey: UsageRequestSortKey, strings: UsageRequestTableLocalizedStrings, palette: UsageRequestTablePalette
    ) {
        self.layoutMode = layoutMode; self.columns = columns; self.activeSortKey = activeSortKey
        layer?.backgroundColor = palette.headerSurfaceCG; bottomDividerLayer.backgroundColor = palette.borderSubtleCG
        let isWide = layoutMode == .wideSingleLine
        for col in UsageRequestColumnID.allCases {
            guard let f = labelsByColumn[col] else { continue }
            let visible = isWide && visibleColumnMask.contains(col)
            if f.isHidden == visible { f.isHidden = !visible }
            if visible { applyStyle(f, strings.wideHeaderTitle(for: col), UsageRequestTableColumns.sortKey(for: col), palette) }
        }
        for col in UsageRequestCompactColumn.allCases {
            guard let f = compactLabels[col] else { continue }
            if f.isHidden == !isWide { f.isHidden = isWide }
            if !isWide { applyStyle(f, strings.compactHeaderTitle(for: col), col.sortKey, palette) }
        }
        needsLayout = true
    }

    private func applyStyle(_ field: NSTextField, _ title: String, _ sortKey: UsageRequestSortKey?, _ palette: UsageRequestTablePalette) {
        let active = sortKey.map { $0 == .estimatedSpeedDescending ? (activeSortKey == .estimatedSpeedDescending || activeSortKey == .decodeSpeedDescending) : ($0 == activeSortKey) } ?? false
        field.stringValue = active ? "\(title) \(activeSortKey == .ttftAscending ? "↑" : "↓")" : title
        field.textColor = active ? palette.accentText : palette.textSecondary
        field.font = active ? UsageRequestAssets.headerActiveFont : UsageRequestAssets.headerFont
    }

    override func layout() {
        super.layout()
        let w = bounds.width, h = bounds.height; guard w > 1, h > 1 else { return }
        CATransaction.begin(); CATransaction.setDisableActions(true)
        let hl = 1.0 / (window?.backingScaleFactor ?? 2.0)
        bottomDividerLayer.frame = CGRect(x: 0, y: h - hl, width: w, height: hl)
        CATransaction.commit()
        columnHitRects.removeAll(keepingCapacity: true)
        let labelY = floor((h - 16) / 2.0)
        switch layoutMode {
        case .wideSingleLine:
            for e in UsageRequestTableColumns.frames(for: columns, in: w) {
                labelsByColumn[e.column]?.frame = NSRect(x: e.x, y: labelY, width: e.width, height: 16)
                if let sk = UsageRequestTableColumns.sortKey(for: e.column) { columnHitRects.append((sk, NSRect(x: e.x - 2, y: 0, width: e.width + 4, height: h))) }
            }
        case .compactTwoLine:
            for e in UsageRequestTableColumns.compactFrames(in: w) {
                compactLabels[e.column]?.frame = NSRect(x: e.x, y: labelY, width: e.width, height: 16)
                if let sk = e.column.sortKey { columnHitRects.append((sk, NSRect(x: e.x - 2, y: 0, width: e.width + 4, height: h))) }
            }
        }
    }

    override func mouseDown(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        if let match = columnHitRects.first(where: { $0.1.contains(pt) }) { onSelectSortKey?(match.0) }
    }
}

@MainActor
private final class UsageRequestNSTableView: NSTableView {
    var onInspectSelectedRow, onCopySelectedRow: (@MainActor () -> Void)?
    var onHoverRowChanged: (@MainActor (Int, Int) -> Void)?
    var contextMenuProvider: (@MainActor (Int) -> NSMenu?)?
    private(set) var hoveredRow: Int = -1
    private var hoverTrackingArea: NSTrackingArea?
    override var acceptsFirstResponder: Bool { true }
    func resetHoveredRow() { hoveredRow = -1 }

    private func updateHoveredRow(to newRow: Int) {
        guard newRow != hoveredRow else { return }
        let old = hoveredRow; hoveredRow = newRow; onHoverRowChanged?(old, newRow)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = hoverTrackingArea { removeTrackingArea(existing) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(area); hoverTrackingArea = area
    }

    override func mouseMoved(with event: NSEvent) { super.mouseMoved(with: event); updateHoveredRow(to: row(at: convert(event.locationInWindow, from: nil))) }
    override func mouseExited(with event: NSEvent) { super.mouseExited(with: event); updateHoveredRow(to: -1) }
    override func menu(for event: NSEvent) -> NSMenu? {
        let r = row(at: convert(event.locationInWindow, from: nil))
        return (r >= 0 && r < numberOfRows) ? contextMenuProvider?(r) : nil
    }

    override func keyDown(with event: NSEvent) {
        if HimalayaKeyboardSafety.canHandleCustomKeyEvent(), (event.keyCode == 36 || event.keyCode == 76), selectedRow >= 0, selectedRow < numberOfRows {
            onInspectSelectedRow?(); return
        }
        super.keyDown(with: event)
    }

    @objc func copy(_ sender: Any?) { onCopySelectedRow?() }
    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        item.action == #selector(copy(_:)) ? (selectedRow >= 0 && selectedRow < numberOfRows) : super.validateUserInterfaceItem(item)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if window?.firstResponder === self, event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
           event.charactersIgnoringModifiers?.lowercased() == "c", selectedRow >= 0, selectedRow < numberOfRows {
            onCopySelectedRow?(); return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

// MARK: - Pure AppKit Reusable Cell (Wide 38pt Single-Line & Compact 50pt Two-Line)

@MainActor
private final class UsageRequestCellView: NSTableCellView {
    private let highlightLayer = CALayer(), topDividerLayer = CALayer()
    private var labelsByColumn: [UsageRequestColumnID: NSTextField] = [:]
    private var compactPrimary: [UsageRequestCompactColumn: NSTextField] = [:]
    private var compactSecondary: [UsageRequestCompactColumn: NSTextField] = [:]
    private var layoutMode: UsageRequestTableLayoutMode = .wideSingleLine
    private var visibleColumns: [UsageRequestColumnID] = []

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true; layer?.masksToBounds = false; highlightLayer.cornerRadius = 6
        layer?.addSublayer(highlightLayer); layer?.addSublayer(topDividerLayer)
        for col in UsageRequestColumnID.allCases {
            let font: NSFont = switch col {
            case .time: UsageRequestAssets.timeFont; case .model: UsageRequestAssets.modelMonoFont
            case .cost: UsageRequestAssets.costFont; case .hitRate: UsageRequestAssets.metricSemiboldFont
            default: UsageRequestAssets.metricRegularFont
            }
            let f = UsageRequestAssets.makeLabel(font: font, alignment: UsageRequestTableColumns.alignment(for: col))
            if col == .model { f.lineBreakMode = .byTruncatingMiddle }
            addSubview(f); labelsByColumn[col] = f
        }
        for col in UsageRequestCompactColumn.allCases {
            let font: NSFont = switch col {
            case .timeModel: UsageRequestAssets.modelMonoFont; case .speed, .cache: UsageRequestAssets.metricSemiboldFont
            case .tokens: UsageRequestAssets.metricRegularFont; case .cost: UsageRequestAssets.costFont
            }
            let p = UsageRequestAssets.makeLabel(font: font, alignment: col.alignment)
            if col == .timeModel { p.lineBreakMode = .byTruncatingMiddle }
            p.isHidden = true; addSubview(p); compactPrimary[col] = p
            let s = UsageRequestAssets.makeLabel(font: UsageRequestAssets.sublineFont, alignment: col.alignment)
            s.isHidden = true; addSubview(s); compactSecondary[col] = s
        }
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override var isFlipped: Bool { true }

    func configure(
        record: UsageRequestRecord, layoutMode: UsageRequestTableLayoutMode, columns: [UsageRequestColumnID],
        visibleColumnMask: UsageRequestColumnMask, showTopDivider: Bool, referenceLocalYear: Int32,
        referenceLocalYearDay: Int32, l10n: L10n, strings: UsageRequestTableLocalizedStrings,
        palette: UsageRequestTablePalette, isSelected: Bool, isHovered: Bool, isWindowActive: Bool
    ) {
        self.layoutMode = layoutMode; self.visibleColumns = columns
        let isWide = layoutMode == .wideSingleLine

        for col in UsageRequestColumnID.allCases {
            guard let f = labelsByColumn[col] else { continue }
            let visible = isWide && visibleColumnMask.contains(col)
            if f.isHidden == visible { f.isHidden = !visible }
            guard visible else { continue }
            switch col {
            case .time: Self.set(f, UsageViewModel.formatLocalRequestRowTime(record.timestamp, referenceYear: referenceLocalYear, referenceYearDay: referenceLocalYearDay), palette.textSecondary)
            case .model: Self.set(f, record.effectiveDisplayModelID, palette.textPrimary)
            case .cost: Self.set(f, record.isPriced ? UsageViewModel.formatDetailedCostUSD(record.totalCostUSD) : strings.unpricedShort, record.isPriced ? palette.textPrimary : palette.statusAmber)
            case .freshInput: Self.set(f, UsageViewModel.formatCCSwitchTokens(record.inputTokens), palette.textPrimary)
            case .output: Self.set(f, UsageViewModel.formatCCSwitchTokens(record.outputTokens), palette.textPrimary)
            case .cacheRead: Self.set(f, UsageViewModel.formatCCSwitchTokens(record.cacheReadTokens), record.cacheReadTokens > 0 ? palette.textPrimary : palette.textTertiary)
            case .cacheWrite: Self.set(f, UsageViewModel.formatCCSwitchTokens(record.cacheWriteTokens), record.cacheWriteTokens > 0 ? palette.textPrimary : palette.textTertiary)
            case .hitRate: Self.set(f, UsageViewModel.formatCCSwitchHitRate(record.cacheHitRate), palette.cacheColor(for: UsageCacheTone.classify(record.cacheHitRate)))
            case .speed:
                Self.set(f, strings.formatPrimarySpeed(for: record), record.speedMeasurementKind == .exactDecode ? palette.textPrimary : palette.textTertiary)
                let tip = strings.speedTooltip(for: record); if f.toolTip != tip { f.toolTip = tip }
            case .firstToken: Self.set(f, UsageViewModel.formatExactSeconds(record.ttftMs.map(Double.init)), record.ttftMs != nil ? palette.textSecondary : palette.textTertiary)
            case .duration: Self.set(f, UsageViewModel.formatExactSeconds(record.totalDurationMs.map(Double.init)), record.totalDurationMs != nil ? palette.textSecondary : palette.textTertiary)
            }
        }

        for col in UsageRequestCompactColumn.allCases {
            guard let p = compactPrimary[col], let s = compactSecondary[col] else { continue }
            if p.isHidden == !isWide { p.isHidden = isWide }
            if s.isHidden == !isWide { s.isHidden = isWide }
            guard !isWide else { continue }
            s.textColor = palette.textTertiary
            switch col {
            case .timeModel:
                Self.set(p, record.effectiveDisplayModelID, palette.textPrimary)
                Self.setText(s, UsageViewModel.formatLocalRequestRowTime(record.timestamp, referenceYear: referenceLocalYear, referenceYearDay: referenceLocalYearDay))
            case .speed:
                Self.set(p, strings.formatPrimarySpeed(for: record), record.speedMeasurementKind == .exactDecode ? palette.textPrimary : palette.textTertiary)
                let tip = strings.speedTooltip(for: record); if p.toolTip != tip { p.toolTip = tip }
                Self.setText(s, record.ttftMs.map { l10n.usageCompactFirstTokenShort(UsageViewModel.formatExactSeconds(Double($0))) } ?? "—")
            case .cache:
                Self.set(p, UsageViewModel.formatCCSwitchHitRate(record.cacheHitRate), palette.cacheColor(for: UsageCacheTone.classify(record.cacheHitRate)))
                let rd = UsageViewModel.formatCCSwitchTokens(record.cacheReadTokens)
                Self.setText(s, (visibleColumnMask.contains(.cacheWrite) && record.cacheWriteTokens > 0) ? "\(rd) · +\(UsageViewModel.formatCCSwitchTokens(record.cacheWriteTokens))" : rd)
            case .tokens:
                Self.set(p, "\(UsageViewModel.formatCCSwitchTokens(record.inputTokens)) / \(UsageViewModel.formatCCSwitchTokens(record.outputTokens))", palette.textPrimary)
                Self.setText(s, l10n.usageCompactTotalTokensShort(UsageViewModel.formatCCSwitchTokens(record.totalTokens)))
            case .cost:
                Self.set(p, record.isPriced ? UsageViewModel.formatDetailedCostUSD(record.totalCostUSD) : strings.unpricedShort, record.isPriced ? palette.textPrimary : palette.statusAmber)
                Self.setText(s, record.totalDurationMs.map { l10n.usageTotalDurationShort(UsageViewModel.formatExactSeconds(Double($0))) } ?? "—")
            }
        }
        topDividerLayer.backgroundColor = palette.borderSubtleCG; topDividerLayer.isHidden = !showTopDivider
        updateHighlight(isSelected: isSelected, isHovered: isHovered, isWindowActive: isWindowActive, palette: palette)
        needsLayout = true
    }

    @inline(__always) private static func setText(_ l: NSTextField, _ v: String) { if l.stringValue != v { l.stringValue = v } }
    @inline(__always) private static func set(_ l: NSTextField, _ v: String, _ c: NSColor) { if l.stringValue != v { l.stringValue = v }; l.textColor = c }

    func updateHighlight(isSelected: Bool, isHovered: Bool, isWindowActive: Bool, palette: UsageRequestTablePalette) {
        CATransaction.begin(); CATransaction.setDisableActions(true)
        highlightLayer.backgroundColor = isSelected ? (isWindowActive ? palette.selectedAccentCG : palette.selectedNeutralCG) : (isHovered ? palette.hoverNeutralCG : palette.clearCG)
        CATransaction.commit()
    }

    override func layout() {
        super.layout()
        let w = bounds.width, h = bounds.height; guard w > 1, h > 1 else { return }
        let padX: CGFloat = (layoutMode == .compactTwoLine && w < 420) ? 6 : UsageRequestTableColumns.rowHorizontalPadding
        CATransaction.begin(); CATransaction.setDisableActions(true)
        let hl = 1.0 / (window?.backingScaleFactor ?? 2.0)
        topDividerLayer.frame = CGRect(x: padX, y: 0, width: max(0, w - padX * 2), height: hl)
        highlightLayer.frame = CGRect(x: 2, y: 2, width: max(0, w - 4), height: max(0, h - 4))
        switch layoutMode {
        case .wideSingleLine:
            let y = floor((h - 17) / 2.0)
            for e in UsageRequestTableColumns.frames(for: visibleColumns, in: w) { labelsByColumn[e.column]?.frame = NSRect(x: e.x, y: y, width: e.width, height: 17) }
        case .compactTwoLine:
            let topY = floor((h - 34) / 2.0), subY = topY + 20
            for e in UsageRequestTableColumns.compactFrames(in: w) {
                compactPrimary[e.column]?.frame = NSRect(x: e.x, y: topY, width: e.width, height: 17)
                compactSecondary[e.column]?.frame = NSRect(x: e.x, y: subY, width: e.width, height: 14)
            }
        }
        CATransaction.commit()
    }
}

// MARK: - Identifiers, Fonts, Palette & Pre-Resolved Localized Strings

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

    static func makeLabel(font: NSFont, alignment: NSTextAlignment) -> NSTextField {
        let f = NSTextField(labelWithString: "")
        f.font = font; f.alignment = alignment; f.lineBreakMode = .byTruncatingTail
        f.maximumNumberOfLines = 1; f.isBezeled = false; f.drawsBackground = false; f.isEditable = false; f.isSelectable = false
        return f
    }
}

@MainActor
private struct UsageRequestTablePalette {
    let textPrimary, textSecondary, textTertiary, accentText, statusGreen, statusAmber, statusRed: NSColor
    let headerSurfaceCG, borderSubtleCG, hoverNeutralCG, selectedNeutralCG, selectedAccentCG, clearCG: CGColor

    static func resolve(theme: HimalayaTheme) -> UsageRequestTablePalette {
        let d = theme.isDark, accentNS = NSColor(theme.accent)
        return UsageRequestTablePalette(
            textPrimary: NSColor(HimalayaColor.textPrimary(d)), textSecondary: NSColor(HimalayaColor.textSecondary(d)),
            textTertiary: NSColor(HimalayaColor.textTertiary(d)), accentText: accentNS,
            statusGreen: NSColor(HimalayaColor.statusGreen(d)), statusAmber: NSColor(HimalayaColor.statusAmber(d)),
            statusRed: NSColor(HimalayaColor.statusRed(d)),
            headerSurfaceCG: NSColor(HimalayaColor.cardSurface(d)).cgColor, borderSubtleCG: NSColor(HimalayaColor.borderSubtle(d)).cgColor,
            hoverNeutralCG: NSColor(HimalayaColor.hoverNeutral(d)).cgColor, selectedNeutralCG: NSColor(HimalayaColor.selectedNeutral(d)).cgColor,
            selectedAccentCG: accentNS.withAlphaComponent(d ? 0.18 : 0.11).cgColor, clearCG: NSColor.clear.cgColor
        )
    }

    func cacheColor(for tone: UsageCacheTone) -> NSColor {
        switch tone { case .warm: statusGreen; case .partial: statusAmber; case .cold: statusRed; case .unavailable: textTertiary }
    }
}

@MainActor
private struct UsageRequestTableLocalizedStrings {
    private let wideHeaderTitles, compactHeaderTitles, bufferedE2ETooltips, unmeasuredTooltips: [String]
    let unpricedShort, bufferedSpeedSuffix: String
    private let exactDecodeTooltip, bufferedE2ETooltipNil: String
    private static let orderedReasons: [UsageSpeedExclusionReason] = [
        .noNativeTiming, .missingTimingComponent, .tooFewOutputTokens,
        .tooShortStreamingDuration, .implausibleBurstSpike, .stalledDuration, .sharedGenerationTiming
    ]

    @inline(__always) private static func reasonIdx(_ r: UsageSpeedExclusionReason) -> Int {
        switch r {
        case .noNativeTiming: 0; case .missingTimingComponent: 1; case .tooFewOutputTokens: 2
        case .tooShortStreamingDuration: 3; case .implausibleBurstSpike: 4; case .stalledDuration: 5; case .sharedGenerationTiming: 6
        }
    }

    static func resolve(l10n: L10n) -> UsageRequestTableLocalizedStrings {
        var wide = Array(repeating: "", count: UsageRequestColumnID.allCases.count)
        for col in UsageRequestColumnID.allCases { wide[UsageRequestColumnMask.bitIndex(for: col)] = l10n.usageRequestColumnLabel(col) }
        return UsageRequestTableLocalizedStrings(
            wideHeaderTitles: wide, compactHeaderTitles: UsageRequestCompactColumn.allCases.map { $0.headerTitle(l10n: l10n) },
            bufferedE2ETooltips: orderedReasons.map { l10n.usageSpeedTooltipBufferedE2E($0) },
            unmeasuredTooltips: orderedReasons.map { l10n.usageSpeedExclusionDetail($0, hasE2EFallback: false) },
            unpricedShort: l10n.usageUnpricedShort, bufferedSpeedSuffix: l10n.usageSpeedBufferedSuffix,
            exactDecodeTooltip: l10n.usageSpeedTooltipExactDecode, bufferedE2ETooltipNil: l10n.usageSpeedTooltipBufferedE2E(nil)
        )
    }

    @inline(__always) func wideHeaderTitle(for col: UsageRequestColumnID) -> String { wideHeaderTitles[UsageRequestColumnMask.bitIndex(for: col)] }
    @inline(__always) func compactHeaderTitle(for col: UsageRequestCompactColumn) -> String { compactHeaderTitles[col.rawValue] }
    @inline(__always) func formatPrimarySpeed(for r: UsageRequestRecord) -> String {
        switch r.speedMeasurementKind {
        case .exactDecode: UsageViewModel.formatExactSpeedInteger(r.decodeTokensPerSecond)
        case .bufferedE2E: UsageViewModel.formatBufferedE2ESpeed(r.e2eTokensPerSecond, suffix: bufferedSpeedSuffix)
        case .unmeasured: "—"
        }
    }
    @inline(__always) func speedTooltip(for r: UsageRequestRecord) -> String {
        switch r.speedMeasurementKind {
        case .exactDecode: exactDecodeTooltip
        case .bufferedE2E: r.speedExclusionReason.map { bufferedE2ETooltips[Self.reasonIdx($0)] } ?? bufferedE2ETooltipNil
        case .unmeasured: unmeasuredTooltips[Self.reasonIdx(r.speedExclusionReason ?? .noNativeTiming)]
        }
    }
}

// MARK: - Requests Tab Container & B8 Diagnostic + 150ms Debounced Search Toolbar

internal struct UsageRequestsTabContentView: View {
    let viewModel: UsageViewModel
    let l10n: L10n
    let isDark: Bool
    let theme: HimalayaTheme
    let isWindowActive: Bool
    @State private var tableLayoutMode: UsageRequestTableLayoutMode = .wideSingleLine

    var body: some View {
        let requestCount = viewModel.filteredRequestCount
        let totalInWindow = viewModel.heroMetrics.totalRequests
        let hasAnyInWindow = viewModel.hasRequestsInWindow
        let isFiltering = viewModel.requestQueryState.isFiltering
        let isAllTime = viewModel.timeWindowSelection == .preset(.all)
        let orderedCols = UsageRequestTableColumns.orderedVisibleColumns(from: viewModel.visibleRequestColumns)

        VStack(alignment: .leading, spacing: 10) {
            UsageRequestToolbarView(viewModel: viewModel, l10n: l10n, isDark: isDark)
            ConcentricCard {
                if !hasAnyInWindow {
                    centeredEmpty {
                        HimalayaEmptyStateView(
                            kind: .initial, title: isAllTime ? l10n.usageEmptyInitialTitle : l10n.usageEmptyWindow,
                            message: l10n.usageEmptyInitialMessage, actionTitle: isAllTime ? l10n.rescan : l10n.usageShowAllRange,
                            actionSystemImage: isAllTime ? "arrow.clockwise" : "calendar"
                        ) { if isAllTime { viewModel.manualRescan() } else { viewModel.resetTimeRangeFilter() } } icon: { UsageModuleMark(size: 20, isSelected: false) }
                    }
                } else {
                    VStack(alignment: .leading, spacing: 0) {
                        if requestCount == 0 && !isFiltering {
                            centeredEmpty {
                                HimalayaEmptyStateView(
                                    kind: .filtered, title: l10n.usageEmptyRequestsFiltered,
                                    actionTitle: l10n.usageClearAllFilters, actionSystemImage: "line.3.horizontal.decrease.circle"
                                ) { viewModel.resetRequestFilters() } icon: { UsageModuleMark(size: 20, isSelected: false) }
                            }
                            .clipped()
                        } else if requestCount == 0 {
                            Color.clear.frame(maxWidth: .infinity, maxHeight: .infinity).transition(.identity)
                        } else {
                            UsageRequestTableView(
                                requestCount: requestCount, recordAtRow: { viewModel.filteredRequestRecord(at: $0) },
                                dataRevision: viewModel.requestDataRevision, scrollToTopToken: viewModel.requestScrollToTopToken,
                                selectedKey: viewModel.selectedRequestKey, visibleColumns: viewModel.visibleRequestColumns,
                                layoutMode: tableLayoutMode, activeSortKey: viewModel.requestSortKey,
                                referenceDate: viewModel.effectiveReferenceDate, theme: theme, isWindowActive: isWindowActive, l10n: l10n,
                                onSelectSortKey: { viewModel.selectRequestSortKey($0) }, onSelectRequest: { viewModel.selectRequestRow($0) },
                                onInspectRequest: { viewModel.inspectRequest($0) }, onCopySummary: { viewModel.copyRequestSummary($0, l10n: l10n) },
                                onFilterModel: { viewModel.selectRequestModelFilter($0) }, fastRowIndexLookup: { viewModel.fastRowIndexInFilteredRequests(for: $0) }
                            )
                            .frame(maxWidth: .infinity, maxHeight: .infinity).clipped().transition(.identity)
                            HimalayaRowDivider()
                            HStack(spacing: 8) {
                                Text(verbatim: l10n.usageRecordCountFooter(requestCount, total: totalInWindow))
                                    .font(.system(size: 11, weight: .medium)).monospacedDigit().foregroundStyle(HimalayaColor.textTertiary(isDark))
                                Spacer(minLength: 8)
                            }
                            .padding(.horizontal, 10).padding(.top, 8).padding(.bottom, 2)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .onGeometryChange(for: UsageRequestTableLayoutMode.self) {
                        UsageRequestTableColumns.layoutMode(for: orderedCols, availableWidth: $0.size.width)
                    } action: { if tableLayoutMode != $0 { tableLayoutMode = $0 } }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .transaction(value: viewModel.requestDataRevision) { $0.animation = nil; $0.disablesAnimations = true }
        .transaction(value: hasAnyInWindow) { $0.animation = nil; $0.disablesAnimations = true }
    }

    private func centeredEmpty<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack { Spacer(minLength: 0); content(); Spacer(minLength: 0) }.frame(maxWidth: .infinity, maxHeight: .infinity).transition(.identity)
    }
}

internal struct UsageRequestToolbarView: View {
    let viewModel: UsageViewModel
    let l10n: L10n
    let isDark: Bool
    @State private var toolbarLayout: UsageTabToolbarLayoutMachine = .unmeasured
    @State private var filterWrapLayout: UsageHeroGridLayoutMachine = .unmeasured

    var body: some View {
        let selectedFilter = viewModel.requestDiagnosticFilter
        let drillState = viewModel.heatmapDrillState
        let selectFilter: @MainActor @Sendable (UsageRequestDiagnosticFilter) -> Void = { viewModel.selectRequestDiagnosticFilter($0) }

        ZStack(alignment: .leading) {
            if toolbarLayout.isTwoRows {
                VStack(alignment: .leading, spacing: 8) {
                    if filterWrapLayout.isTwoByTwo {
                        VStack(alignment: .leading, spacing: 6) {
                            drillReturnButton(drillState)
                            UsageRequestDiagnosticFilterStripView(selectedFilter: selectedFilter, isWrapped: true, l10n: l10n, isDark: isDark, onSelect: selectFilter)
                        }
                    } else {
                        HStack(spacing: 8) {
                            drillReturnButton(drillState)
                            UsageRequestDiagnosticFilterStripView(selectedFilter: selectedFilter, isWrapped: false, l10n: l10n, isDark: isDark, onSelect: selectFilter)
                            Spacer(minLength: 0)
                        }
                    }
                    UsageRequestDebouncedSearchField(viewModel: viewModel, l10n: l10n, isDark: isDark).frame(minWidth: 0, maxWidth: .infinity)
                }
            } else {
                HStack(spacing: 8) {
                    drillReturnButton(drillState)
                    UsageRequestDiagnosticFilterStripView(selectedFilter: selectedFilter, isWrapped: false, l10n: l10n, isDark: isDark, onSelect: selectFilter)
                    Spacer(minLength: 8)
                    UsageRequestDebouncedSearchField(viewModel: viewModel, l10n: l10n, isDark: isDark).frame(minWidth: 160, maxWidth: 248)
                }
            }
        }
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        .usageObserveWidth { width in
            let next = UsageTabToolbarLayoutMachine.next(from: toolbarLayout, width: Double(width))
            if toolbarLayout != next { toolbarLayout = next }
            let nextWrap = UsageHeroGridLayoutMachine.next(from: filterWrapLayout, width: Double(width))
            if filterWrapLayout != nextWrap { filterWrapLayout = nextWrap }
        }
    }

    @ViewBuilder
    private func drillReturnButton(_ state: UsageHeatmapDrillState) -> some View {
        if case .active(let filter, let returnTab) = state {
            UsageHeatmapDrillReturnButton(title: l10n.usageDetailBackButtonLabel(returnTab), helpText: l10n.usageHeatmapDrillChipLabel(filter), isDark: isDark) {
                viewModel.returnFromHeatmapDrill()
            }
        }
    }
}

private struct UsageRequestDiagnosticFilterOption: Identifiable, Sendable, Equatable {
    let filter: UsageRequestDiagnosticFilter; let title, helpText: String
    var id: UsageRequestDiagnosticFilter { filter }
}

private struct UsageRequestDiagnosticFilterStripView: View {
    let selectedFilter: UsageRequestDiagnosticFilter; let isWrapped: Bool; let l10n: L10n; let isDark: Bool
    let onSelect: @MainActor @Sendable (UsageRequestDiagnosticFilter) -> Void
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    var body: some View {
        let trackShape = RoundedRectangle(cornerRadius: HimalayaRadius.control, style: .continuous)
        let options = UsageRequestDiagnosticFilter.allCases.map {
            UsageRequestDiagnosticFilterOption(filter: $0, title: l10n.usageRequestDiagnosticFilterLabel($0), helpText: l10n.usageRequestDiagnosticFilterHelp($0))
        }
        VStack(alignment: .leading, spacing: 2) {
            if isWrapped {
                let first = Array(options.prefix(3)), second = Array(options.dropFirst(3))
                optionRow(first); if !second.isEmpty { optionRow(second) }
            } else {
                optionRow(options).frame(height: HimalayaControlHeight.standard)
            }
        }
        .padding(2).background(HimalayaColor.segmentedTrack(isDark), in: trackShape)
        .overlay(trackShape.strokeBorder(HimalayaColor.borderSubtle(isDark, increasedContrast: colorSchemeContrast == .increased), lineWidth: 1))
    }

    private func optionRow(_ items: [UsageRequestDiagnosticFilterOption]) -> some View {
        HStack(spacing: 2) {
            ForEach(items) { @Sendable option in
                UsageRequestDiagnosticFilterOptionButton(
                    filter: option.filter, title: option.title, helpText: option.helpText,
                    isSelected: selectedFilter == option.filter, isDark: isDark, onSelect: onSelect
                )
            }
        }
    }
}

private struct UsageRequestDiagnosticFilterOptionButton: View {
    let filter: UsageRequestDiagnosticFilter; let title, helpText: String; let isSelected, isDark: Bool
    let onSelect: @MainActor @Sendable (UsageRequestDiagnosticFilter) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hoverPhase: UsageHoverPhase = .idle
    @State private var focusPhase: UsageFocusPhase = .idle
    @FocusState private var isFocused: Bool

    nonisolated init(filter: UsageRequestDiagnosticFilter, title: String, helpText: String, isSelected: Bool, isDark: Bool, onSelect: @escaping @MainActor @Sendable (UsageRequestDiagnosticFilter) -> Void) {
        self.filter = filter; self.title = title; self.helpText = helpText; self.isSelected = isSelected; self.isDark = isDark; self.onSelect = onSelect
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
        let bg = isSelected ? HimalayaColor.cardSurface(isDark) : (hoverPhase.isHovered ? HimalayaColor.hoverNeutral(isDark) : .clear)
        Button { HimalayaHaptics.snap(); onSelect(filter) } label: {
            Text(verbatim: title).font(.system(size: 11.5, weight: isSelected ? .semibold : .medium))
                .foregroundStyle(isSelected ? HimalayaColor.textPrimary(isDark) : HimalayaColor.textSecondary(isDark))
                .lineLimit(1).fixedSize(horizontal: true, vertical: false).padding(.horizontal, 8).frame(height: 28)
                .background(bg, in: shape)
                .overlay(HimalayaFocusRing(shape: shape, isVisible: focusPhase.isKeyboard))
                .frame(minHeight: HimalayaHitTarget.minimum).contentShape(Rectangle())
        }
        .buttonStyle(HimalayaPressButtonStyle()).focusEffectDisabled().focused($isFocused)
        .help(helpText).accessibilityLabel(title).accessibilityAddTraits(isSelected ? .isSelected : [])
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: isSelected)
        .onHover { hoverPhase = $0 ? .hovered : .idle }
        .onChange(of: isFocused) { _, f in focusPhase = (f && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()) ? .keyboard : .idle }
    }
}

private struct UsageHeatmapDrillReturnButton: View {
    let title, helpText: String; let isDark: Bool; let action: @MainActor () -> Void
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hoverPhase: UsageHoverPhase = .idle
    @State private var focusPhase: UsageFocusPhase = .idle
    @FocusState private var isFocused: Bool

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: HimalayaRadius.control, style: .continuous)
        Button { HimalayaHaptics.snap(); action() } label: {
            HStack(spacing: 4) {
                HimalayaIcon("chevron.left", size: 10).foregroundStyle(HimalayaColor.textSecondary(isDark))
                Text(verbatim: title).font(.system(size: 11.5, weight: .medium)).foregroundStyle(HimalayaColor.textPrimary(isDark))
                    .lineLimit(1).fixedSize(horizontal: true, vertical: false)
            }
            .padding(.horizontal, 9)
            .frame(height: HimalayaControlHeight.standard)
            .background(hoverPhase.isHovered ? HimalayaColor.controlSurfaceHover(isDark) : HimalayaColor.controlSurface(isDark), in: shape)
            .overlay(ZStack {
                shape.strokeBorder(HimalayaColor.borderControl(isDark, increasedContrast: colorSchemeContrast == .increased), lineWidth: 1)
                HimalayaFocusRing(shape: shape, isVisible: focusPhase.isKeyboard)
            })
            .frame(minHeight: HimalayaHitTarget.minimum).contentShape(Rectangle())
        }
        .buttonStyle(HimalayaPressButtonStyle()).focusEffectDisabled().focused($isFocused)
        .help(helpText).accessibilityLabel(title)
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: hoverPhase)
        .onHover { hoverPhase = $0 ? .hovered : .idle }
        .onChange(of: isFocused) { _, f in focusPhase = (f && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()) ? .keyboard : .idle }
    }
}

private struct UsageRequestDebouncedSearchField: View {
    let viewModel: UsageViewModel; let l10n: L10n; let isDark: Bool
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @State private var draftText: String = ""
    @FocusState private var isSearchFocused: Bool

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: HimalayaRadius.control, style: .continuous)
        let hasText = !draftText.isEmpty, isPending = viewModel.isSearchPending
        HStack(spacing: 0) {
            LeadingIndicatorSlot(
                idleContent: .symbol(name: "magnifyingglass", size: 11.5, color: HimalayaColor.textTertiary(isDark)),
                isLoading: isPending, isConfirmed: false, checkmarkSize: 11.5,
                checkmarkColor: HimalayaColor.statusGreen(isDark), spinnerTint: HimalayaColor.textSecondary(isDark), trailingSpacing: 6
            )
            TextField(l10n.usageRequestSearchPlaceholder, text: $draftText)
                .textFieldStyle(.plain).font(.system(size: 12)).foregroundStyle(HimalayaColor.textPrimary(isDark))
                .autocorrectionDisabled(true).focused($isSearchFocused).padding(.trailing, hasText ? 24 : 0)
                .onSubmit { viewModel.submitRequestSearchImmediately(draftText) }
                .onKeyPress(.escape) { handleEscape() }.onExitCommand { _ = handleEscape() }
        }
        .padding(.leading, 9).padding(.trailing, 8).frame(height: HimalayaControlHeight.standard)
        .background(HimalayaColor.inputSurface(isDark), in: shape)
        .overlay(ZStack {
            shape.strokeBorder(HimalayaColor.borderControl(isDark, increasedContrast: colorSchemeContrast == .increased), lineWidth: 1)
            HimalayaFocusRing(shape: shape, isVisible: isSearchFocused)
        })
        .overlay(alignment: .trailing) {
            if hasText {
                UsageRequestSearchClearButton(helpText: l10n.usageRequestSearchClearHelp, isDark: isDark) {
                    draftText = ""; viewModel.clearRequestSearch()
                }
                .padding(.trailing, 4)
            }
        }
        .onAppear { if draftText != viewModel.searchQueryText { draftText = viewModel.searchQueryText } }
        .onChange(of: draftText) { _, newValue in if newValue != viewModel.searchQueryText { viewModel.updateRequestSearchQuery(newValue) } }
        .onChange(of: viewModel.searchQueryText) { _, external in if draftText != external { draftText = external } }
    }

    private func handleEscape() -> KeyPress.Result {
        guard HimalayaKeyboardSafety.canHandleCustomKeyEvent(), isSearchFocused else { return .ignored }
        if !draftText.isEmpty { draftText = ""; viewModel.clearRequestSearch(); return .handled }
        isSearchFocused = false; NSApp?.keyWindow?.makeFirstResponder(nil); return .handled
    }
}

private struct UsageRequestSearchClearButton: View {
    let helpText: String; let isDark: Bool; let action: @MainActor () -> Void
    @State private var hoverPhase: UsageHoverPhase = .idle
    @State private var focusPhase: UsageFocusPhase = .idle
    @FocusState private var isFocused: Bool

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 5, style: .continuous)
        Button { HimalayaHaptics.snap(); action() } label: {
            HimalayaIcon("xmark.circle.fill", size: 12)
                .foregroundStyle(hoverPhase.isHovered ? HimalayaColor.textSecondary(isDark) : HimalayaColor.textTertiary(isDark))
                .frame(width: 24, height: 24)
                .overlay(HimalayaFocusRing(shape: shape, isVisible: focusPhase.isKeyboard))
                .frame(minHeight: HimalayaHitTarget.minimum).contentShape(Rectangle())
        }
        .buttonStyle(.plain).focusEffectDisabled().focused($isFocused)
        .help(helpText).accessibilityLabel(helpText)
        .onHover { hoverPhase = $0 ? .hovered : .idle }
        .onChange(of: isFocused) { _, f in focusPhase = (f && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()) ? .keyboard : .idle }
    }
}
