import AppKit
import Foundation
import HimalayaCore
import HimalayaDesign
import SwiftUI

public struct LogsModuleView: View {
    @Bindable public var viewModel: LogsViewModel
    public let l10n: L10n
    public let searchFocusToken: UInt64

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.himalayaTheme) private var theme
    @Environment(\.controlActiveState) private var controlActiveState

    public init(
        viewModel: LogsViewModel,
        l10n: L10n,
        searchFocusToken: UInt64 = 0
    ) {
        self.viewModel = viewModel
        self.l10n = l10n
        self.searchFocusToken = searchFocusToken
    }

    public var body: some View {
        let entries = viewModel.cachedFilteredEntries
        let countBadgeText = viewModel.evictedCount > 0
            ? "\(viewModel.entryCount) / \(viewModel.capacity) · \(l10n.logsOverwritten(viewModel.evictedCount))"
            : "\(viewModel.entryCount) / \(viewModel.capacity)"

        HimalayaPageScaffold(
            moduleKey: WorkspaceModuleID.logs.rawValue,
            title: l10n.moduleLogs,
            layoutMode: .fillViewport
        ) {
            WorkspaceModuleIconView(moduleID: .logs, size: 20)
        } content: {
            VStack(alignment: .leading, spacing: 14) {
                LogsFilterCardView(
                    viewModel: viewModel,
                    l10n: l10n,
                    searchFocusToken: searchFocusToken
                )

                LogsStreamCardView(
                    viewModel: viewModel,
                    entries: entries,
                    theme: theme,
                    isWindowActive: controlActiveState != .inactive,
                    isDark: colorScheme == .dark,
                    l10n: l10n
                )
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .headerBadge {
            HimalayaBadge(countBadgeText, tone: .neutral, monospaced: true)
        }
        .headerUtilities {
            HStack(spacing: 6) {
                HimalayaIconButton(
                    systemImage: "square.and.arrow.up",
                    helpText: l10n.logsExport,
                    isDisabled: entries.isEmpty
                ) {
                    viewModel.exportVisibleLogs()
                }

                HimalayaIconButton(
                    systemImage: "folder",
                    helpText: l10n.logsRevealInFinder
                ) {
                    viewModel.revealLogFile()
                }
            }
        }
        .headerSecondary {
            HimalayaSecondaryButton(
                viewModel.selectedEntry != nil ? l10n.logsCopySelected : l10n.logsCopy,
                systemImage: "doc.on.doc",
                isConfirmed: viewModel.isCopyConfirmed,
                isDisabled: entries.isEmpty
            ) {
                viewModel.copySelectedOrVisibleLogs(l10n: l10n)
            }
        }
        .headerPrimary {
            LogsClearConfirmButton(
                clearMachine: viewModel.clearMachine,
                isDisabled: viewModel.entryCount == 0,
                isConfirmed: viewModel.isClearConfirmed,
                l10n: l10n
            ) {
                viewModel.handleClearButtonTap(l10n: l10n)
            }
        }
        .headerOverflowMenu(helpText: l10n.moreActions) {
            Button(viewModel.selectedEntry != nil ? l10n.logsCopySelected : l10n.logsCopy) {
                viewModel.copySelectedOrVisibleLogs(l10n: l10n)
            }
            .disabled(entries.isEmpty)

            Button(l10n.logsExport) {
                viewModel.exportVisibleLogs()
            }
            .disabled(entries.isEmpty)

            Button(l10n.logsRevealInFinder) {
                viewModel.revealLogFile()
            }
        }
        .onAppear {
            viewModel.setVisible(true)
        }
        .onDisappear {
            viewModel.setVisible(false)
        }
        .onKeyPress(.escape) {
            guard HimalayaKeyboardSafety.canHandleCustomKeyEvent() else {
                return .ignored
            }
            if viewModel.clearMachine.isConfirming {
                viewModel.cancelClearConfirmation()
                return .handled
            }
            if viewModel.selectedEntryID != nil {
                viewModel.clearSelection()
                return .handled
            }
            return .ignored
        }
    }
}

// MARK: - Two-Step In-Place Locked-Width Clear Button (Zero Modal, Zero Displacement)

private struct LogsClearConfirmButton: View {
    let clearMachine: LogsClearMachine
    let isDisabled: Bool
    let isConfirmed: Bool
    let l10n: L10n
    let action: @MainActor () -> Void

    var body: some View {
        let confirmingSeconds = clearMachine.remainingSeconds
        let idleTitle = l10n.logsClear
        let confirmPlaceholder = l10n.logsClearConfirmCountdown(3)

        // Hidden widest placeholder locks width across .idle <-> .confirmingClear(3..1) (0pt shift).
        ZStack {
            HimalayaDestructiveButton(confirmPlaceholder, systemImage: "trash", prominence: .solid) {}
                .hidden()
                .allowsHitTesting(false)
                .accessibilityHidden(true)

            HimalayaSecondaryButton(idleTitle, systemImage: "trash") {}
                .hidden()
                .allowsHitTesting(false)
                .accessibilityHidden(true)

            if let seconds = confirmingSeconds {
                HimalayaDestructiveButton(
                    l10n.logsClearConfirmCountdown(seconds),
                    systemImage: "exclamationmark.triangle",
                    prominence: .solid,
                    isDisabled: isDisabled,
                    fullWidth: true,
                    action: action
                )
                .accessibilityLabel(l10n.logsClearConfirmAccessibility)
            } else {
                HimalayaSecondaryButton(
                    idleTitle,
                    systemImage: "trash",
                    isConfirmed: isConfirmed,
                    isDisabled: isDisabled,
                    fullWidth: true,
                    action: action
                )
            }
        }
        .fixedSize(horizontal: true, vertical: false)
    }
}

// MARK: - Card 01 · Global Level & Filters

private struct CategoryMenuOption: Identifiable, Sendable, Equatable {
    let id: String
    let category: AppLogCategory?
    let title: String

    nonisolated static func allOptions(l10n: L10n) -> [CategoryMenuOption] {
        var result: [CategoryMenuOption] = [
            CategoryMenuOption(id: "all", category: nil, title: l10n.logsAllCategories)
        ]
        result.reserveCapacity(AppLogCategory.allCases.count + 1)
        for category in AppLogCategory.allCases {
            result.append(
                CategoryMenuOption(
                    id: category.rawValue,
                    category: category,
                    title: l10n.logCategoryName(category)
                )
            )
        }
        return result
    }
}

private struct LevelFilterMenuOption: Identifiable, Sendable, Equatable {
    let id: Int
    let level: AppLogLevel?
    let title: String

    nonisolated static func allOptions(l10n: L10n) -> [LevelFilterMenuOption] {
        var result: [LevelFilterMenuOption] = [
            LevelFilterMenuOption(id: -1, level: nil, title: l10n.logsAllLevels)
        ]
        result.reserveCapacity(AppLogLevel.allCases.count + 1)
        for level in AppLogLevel.allCases {
            result.append(
                LevelFilterMenuOption(
                    id: level.rawValue,
                    level: level,
                    title: level.displayName
                )
            )
        }
        return result
    }
}

private struct LogsFilterCardView: View {
    @Bindable var viewModel: LogsViewModel
    let l10n: L10n
    let searchFocusToken: UInt64

    var body: some View {
        let levelOptions: [HimalayaSegmentedOption<AppLogLevel>] = [
            HimalayaSegmentedOption(.debug, title: AppLogLevel.debug.displayName),
            HimalayaSegmentedOption(.info, title: AppLogLevel.info.displayName),
            HimalayaSegmentedOption(.warning, title: AppLogLevel.warning.displayName),
            HimalayaSegmentedOption(.error, title: AppLogLevel.error.displayName)
        ]
        let categoryOptions = CategoryMenuOption.allOptions(l10n: l10n)
        let filterLevelOptions = LevelFilterMenuOption.allOptions(l10n: l10n)
        let selectedCategoryTitle = viewModel.selectedCategory.map { l10n.logCategoryName($0) } ?? l10n.logsAllCategories
        let selectedFilterLevelTitle = viewModel.filterLevel?.displayName ?? l10n.logsAllLevels

        let onSelectCategory: @MainActor @Sendable (AppLogCategory?) -> Void = { category in
            viewModel.selectedCategory = category
        }
        let onSelectFilterLevel: @MainActor @Sendable (AppLogLevel?) -> Void = { level in
            viewModel.filterLevel = level
        }

        VStack(alignment: .leading, spacing: 0) {
            HimalayaSectionHeader(index: "01", title: l10n.logsSectionFilter)
            ConcentricCard {
                LabeledRow(l10n.logsGlobalLevel) {
                    HimalayaSegmentedControl(
                        options: levelOptions,
                        selection: $viewModel.globalLogLevel
                    )
                }

                HimalayaRowDivider()

                HStack(spacing: 8) {
                    LogsFilterMenuPill(
                        title: selectedCategoryTitle,
                        isActive: viewModel.selectedCategory != nil,
                        clearHelpText: l10n.logsResetCategoryFilterHelp,
                        onClear: { viewModel.selectedCategory = nil }
                    ) {
                        ForEach(categoryOptions) { @Sendable option in
                            CategoryMenuItemButton(option: option, onSelect: onSelectCategory)
                        }
                    }
                    .frame(minWidth: 112)

                    LogsFilterMenuPill(
                        title: selectedFilterLevelTitle,
                        isActive: viewModel.filterLevel != nil,
                        clearHelpText: l10n.logsResetLevelFilterHelp,
                        onClear: { viewModel.filterLevel = nil }
                    ) {
                        ForEach(filterLevelOptions) { @Sendable option in
                            LevelFilterMenuItemButton(option: option, onSelect: onSelectFilterLevel)
                        }
                    }
                    .frame(minWidth: 96)

                    LogsSearchFieldView(
                        searchQuery: $viewModel.searchQuery,
                        placeholder: l10n.logsSearchPlaceholder,
                        clearHelpText: l10n.logsClearSearchHelp,
                        focusToken: searchFocusToken
                    )
                    .layoutPriority(1)
                }
                .padding(.horizontal, 4)
                .frame(minHeight: HimalayaControlHeight.rowMin)
            }
        }
    }
}

/// Filter menu pill with accent-tinted active state and independent trailing `×` reset button
/// mounted via `.overlay(alignment: .trailing)` (`DESIGN.md` §8.1).
private struct LogsFilterMenuPill<MenuContent: View>: View {
    let title: String
    let isActive: Bool
    let clearHelpText: String
    let onClear: @MainActor () -> Void
    private let menuContent: MenuContent

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.himalayaTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false
    @State private var isKeyboardFocused = false
    @FocusState private var isFocused: Bool

    init(
        title: String,
        isActive: Bool,
        clearHelpText: String,
        onClear: @escaping @MainActor () -> Void,
        @ViewBuilder content: () -> MenuContent
    ) {
        self.title = title
        self.isActive = isActive
        self.clearHelpText = clearHelpText
        self.onClear = onClear
        self.menuContent = content()
    }

    var body: some View {
        let isDark = colorScheme == .dark
        let increasedContrast = colorSchemeContrast == .increased
        let shape = RoundedRectangle(cornerRadius: HimalayaRadius.control, style: .continuous)
        let bgColor: Color = if isActive {
            theme.accent.opacity(isHovered ? (isDark ? 0.24 : 0.16) : (isDark ? 0.18 : 0.12))
        } else {
            isHovered ? HimalayaColor.controlSurfaceHover(isDark) : HimalayaColor.controlSurface(isDark)
        }
        let borderColor: Color = if isActive {
            theme.accent.opacity(increasedContrast ? 0.65 : (isDark ? 0.45 : 0.38))
        } else {
            HimalayaColor.borderControl(isDark, increasedContrast: increasedContrast)
        }
        let textColor: Color = isActive ? theme.accent : HimalayaColor.textPrimary(isDark)

        Menu {
            menuContent
        } label: {
            HStack(spacing: 6) {
                Text(title)
                    .font(.system(size: 12.5, weight: isActive ? .semibold : .medium))
                    .foregroundStyle(textColor)
                    .lineLimit(1)
                    .truncationMode(.tail)

                Spacer(minLength: 4)

                if isActive {
                    // Reserve exact width for the overlaid independent `×` clear button.
                    Color.clear
                        .frame(width: 16, height: 16)
                } else {
                    HimalayaIcon("chevron.up.chevron.down", size: 10)
                        .foregroundStyle(HimalayaColor.textTertiary(isDark))
                        .accessibilityHidden(true)
                }
            }
            .padding(.leading, 11)
            .padding(.trailing, isActive ? 8 : 10)
            .frame(height: HimalayaControlHeight.standard)
            .background(bgColor, in: shape)
            .overlay(
                ZStack {
                    shape.strokeBorder(borderColor, lineWidth: 1)
                    HimalayaFocusRing(shape: shape, isVisible: isKeyboardFocused)
                }
            )
            .frame(minHeight: HimalayaHitTarget.minimum)
            .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .buttonStyle(HimalayaPressButtonStyle())
        .focusEffectDisabled()
        .focused($isFocused)
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: isHovered)
        .accessibilityLabel(title)
        .onHover { isHovered = $0 }
        .onChange(of: isFocused) { _, focused in
            isKeyboardFocused = focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()
        }
        .overlay(alignment: .trailing) {
            if isActive {
                LogsInlineClearButton(
                    width: 24,
                    iconColor: theme.accent,
                    helpText: clearHelpText,
                    action: onClear
                )
                .padding(.trailing, 4)
            }
        }
    }
}

/// Inline circular `×` clear button with concentric `@FocusState` + `HimalayaFocusRing` and 44pt vertical hit target.
private struct LogsInlineClearButton: View {
    let width: CGFloat
    let iconColor: Color
    let helpText: String
    let action: () -> Void

    @State private var isKeyboardFocused = false
    @FocusState private var isFocused: Bool

    var body: some View {
        let shape = Circle()

        Button {
            HimalayaHaptics.tap()
            action()
        } label: {
            HimalayaIcon("xmark.circle.fill", size: 12.5)
                .foregroundStyle(iconColor)
                .frame(width: 20, height: 20)
                .overlay(HimalayaFocusRing(shape: shape, isVisible: isKeyboardFocused))
                .frame(width: width, height: HimalayaControlHeight.standard)
                .frame(minHeight: HimalayaHitTarget.minimum)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .focused($isFocused)
        .accessibilityLabel(helpText)
        .help(helpText)
        .onChange(of: isFocused) { _, focused in
            isKeyboardFocused = focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()
        }
    }
}

/// Search field with `⌘F` focus reception, trailing `×` clear button when non-empty,
/// and two-stage `Esc` chain (guarded by `HimalayaKeyboardSafety.canHandleCustomKeyEvent()`).
private struct LogsSearchFieldView: View {
    @Binding var searchQuery: String
    let placeholder: String
    let clearHelpText: String
    let focusToken: UInt64

    @Environment(\.colorScheme) private var colorScheme
    @FocusState private var isSearchFocused: Bool

    var body: some View {
        let isDark = colorScheme == .dark
        let hasText = !searchQuery.isEmpty

        TextField(placeholder, text: $searchQuery)
            .autocorrectionDisabled(true)
            .focused($isSearchFocused)
            .padding(.trailing, hasText ? 22 : 0)
            .himalayaInputChrome()
            .overlay(alignment: .trailing) {
                if hasText {
                    LogsInlineClearButton(
                        width: 26,
                        iconColor: HimalayaColor.textTertiary(isDark),
                        helpText: clearHelpText
                    ) {
                        searchQuery = ""
                    }
                    .padding(.trailing, 4)
                }
            }
            .onChange(of: focusToken) { _, newToken in
                guard newToken > 0 else { return }
                isSearchFocused = true
            }
            .onKeyPress(.escape) {
                handleEscape()
            }
            .onExitCommand {
                _ = handleEscape()
            }
    }

    private func handleEscape() -> KeyPress.Result {
        guard HimalayaKeyboardSafety.canHandleCustomKeyEvent() else {
            return .ignored
        }
        guard isSearchFocused else {
            return .ignored
        }
        if !searchQuery.isEmpty {
            searchQuery = ""
            return .handled
        }
        isSearchFocused = false
        NSApp?.keyWindow?.makeFirstResponder(nil)
        return .handled
    }
}

private struct CategoryMenuItemButton: View {
    let option: CategoryMenuOption
    let onSelect: @MainActor @Sendable (AppLogCategory?) -> Void

    nonisolated init(
        option: CategoryMenuOption,
        onSelect: @escaping @MainActor @Sendable (AppLogCategory?) -> Void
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

private struct LevelFilterMenuItemButton: View {
    let option: LevelFilterMenuOption
    let onSelect: @MainActor @Sendable (AppLogLevel?) -> Void

    nonisolated init(
        option: LevelFilterMenuOption,
        onSelect: @escaping @MainActor @Sendable (AppLogLevel?) -> Void
    ) {
        self.option = option
        self.onSelect = onSelect
    }

    var body: some View {
        Button(option.title) {
            onSelect(option.level)
        }
    }
}

// MARK: - Card 02 · Fixed-Viewport Virtualized Native Log Stream + Floating Pill + Detail Bar

private struct LogsStreamCardView: View {
    let viewModel: LogsViewModel
    let entries: [AppLogEntry]
    let theme: HimalayaTheme
    let isWindowActive: Bool
    let isDark: Bool
    let l10n: L10n

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HimalayaSectionHeader(index: "02", title: l10n.logsSectionStream)
            ConcentricCard {
                if viewModel.entryCount == 0 {
                    VStack {
                        Spacer(minLength: 0)
                        HimalayaEmptyStateView(
                            kind: .initial,
                            title: l10n.logsEmptyInitialTitle,
                            message: l10n.logsEmptyInitialMessage
                        ) {
                            LogsModuleMark(size: 20, isSelected: false)
                        }
                        Spacer(minLength: 0)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if entries.isEmpty {
                    VStack {
                        Spacer(minLength: 0)
                        HimalayaEmptyStateView(
                            kind: .filtered,
                            title: l10n.logsEmptyFilteredTitle,
                            message: l10n.logsEmptyFilteredMessage,
                            actionTitle: l10n.logsResetFilters,
                            actionSystemImage: "arrow.counterclockwise"
                        ) {
                            viewModel.resetFilters()
                        } icon: {
                            LogsModuleMark(size: 20, isSelected: false)
                        }
                        Spacer(minLength: 0)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    VStack(spacing: 0) {
                        ZStack(alignment: .top) {
                            LogStreamTableView(
                                entries: entries,
                                filterRevision: viewModel.filterRevision,
                                filterResetToken: viewModel.filterResetToken,
                                scrollToTopToken: viewModel.scrollToTopToken,
                                selectedEntryID: viewModel.selectedEntryID,
                                theme: theme,
                                isWindowActive: isWindowActive,
                                copiedEntryID: viewModel.copiedEntryID,
                                l10n: l10n,
                                formattedTimeFor: { entry in viewModel.formattedTimestamp(for: entry) },
                                onSelectEntry: { id in viewModel.selectedEntryID = id },
                                onCopyEntry: { entry in viewModel.copySingleEntry(entry, l10n: l10n) },
                                onScrollFollowChanged: { isAtTop in viewModel.updateScrollFollow(isAtTop: isAtTop) },
                                onNewEntriesWhilePaused: { count in viewModel.recordNewEntriesWhilePaused(count) }
                            )
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .clipShape(RoundedRectangle(cornerRadius: HimalayaRadius.cardInner, style: .continuous))

                            if viewModel.isScrollToTopPillVisible {
                                LogsScrollToTopPill(
                                    count: viewModel.followState.pendingNewCount,
                                    l10n: l10n
                                ) {
                                    viewModel.requestScrollToTop()
                                }
                                .accessibilityIdentifier("logs.scrollToTop.pill")
                                .transition(.opacity)
                            }
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .animation(
                            HimalayaMotion.fast(reduceMotion: reduceMotion),
                            value: viewModel.isScrollToTopPillVisible
                        )

                        if let selected = viewModel.selectedEntry {
                            HimalayaRowDivider()
                                .padding(.top, 6)

                            LogsSelectedEntryDetailBar(
                                entry: selected,
                                formattedTimestamp: viewModel.formattedTimestamp(for: selected),
                                isCopied: viewModel.copiedEntryID == selected.id,
                                isDark: isDark,
                                l10n: l10n,
                                onCopy: { viewModel.copySingleEntry(selected, l10n: l10n) },
                                onClose: { viewModel.clearSelection() }
                            )
                            .padding(.top, 8)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

/// Floating `24pt` capsule pill shown when scroll-follow is paused and new logs arrive (`DESIGN.md` §8.1).
/// Strictly follows 5-step modifier order (`24pt` visual capsule -> `.background` -> `.overlay` with
/// solid-surface `HimalayaFocusRing` -> `44pt` invisible hit target -> `.focusEffectDisabled()`).
private struct LogsScrollToTopPill: View {
    let count: Int
    let l10n: L10n
    let action: @MainActor () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.himalayaTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.smokeLayoutProbe) private var smokeLayoutProbe
    @State private var isHovered = false
    @State private var isKeyboardFocused = false
    @FocusState private var isFocused: Bool

    var body: some View {
        let isDark = colorScheme == .dark
        let shape = Capsule(style: .circular)

        Button(action: trigger) {
            HStack(spacing: 5) {
                HimalayaIcon("arrow.up", size: 10)
                    .accessibilityHidden(true)
                Text(verbatim: l10n.logsNewEntriesScrollToTop(count))
                    .font(.system(size: 11, weight: .semibold))
                    .monospacedDigit()
                    .lineLimit(1)
            }
            .foregroundStyle(theme.accentForeground)
            .padding(.horizontal, 11)
            .frame(height: HimalayaControlHeight.badge)
            .background(theme.accent.opacity(isHovered ? 0.90 : 1.0), in: shape)
            .overlay(
                ZStack {
                    shape.strokeBorder(Color.white.opacity(isDark ? 0.16 : 0.25), lineWidth: 1)
                    HimalayaFocusRing(shape: shape, isVisible: isKeyboardFocused, isSolidSurface: true)
                }
            )
            .shadow(color: Color.black.opacity(isDark ? 0.35 : 0.14), radius: 6, y: 2)
            .smokeLayoutReport(.logsScrollToTopPill, using: smokeLayoutProbe)
            .frame(minHeight: HimalayaHitTarget.minimum)
            .contentShape(Rectangle())
        }
        .buttonStyle(HimalayaPressButtonStyle())
        .focusEffectDisabled()
        .focused($isFocused)
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: isHovered)
        .onHover { isHovered = $0 }
        .onChange(of: isFocused) { _, focused in
            isKeyboardFocused = focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()
        }
    }

    private func trigger() {
        HimalayaHaptics.tap()
        action()
    }
}

/// Expandable detail panel for the selected log entry (full selectable text + explicit Copy + Esc/× dismiss).
private struct LogsSelectedEntryDetailBar: View {
    let entry: AppLogEntry
    let formattedTimestamp: String
    let isCopied: Bool
    let isDark: Bool
    let l10n: L10n
    let onCopy: @MainActor () -> Void
    let onClose: @MainActor () -> Void

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: HimalayaRadius.cardInner, style: .continuous)

        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                HimalayaIcon("list.bullet.rectangle.portrait", size: 12)
                    .foregroundStyle(HimalayaColor.textSecondary(isDark))
                    .accessibilityHidden(true)

                Text(verbatim: formattedTimestamp)
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(HimalayaColor.textSecondary(isDark))

                HimalayaBadge(entry.level.shortCode, tone: Self.badgeTone(for: entry.level), monospaced: true)

                Text(verbatim: "\(l10n.logCategoryName(entry.category)) · \(entry.source)")
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundStyle(HimalayaColor.textSecondary(isDark))
                    .lineLimit(1)
                    .truncationMode(.tail)

                Spacer(minLength: 6)

                HimalayaIconButton(
                    systemImage: "doc.on.doc",
                    helpText: l10n.logsCopyEntry,
                    isConfirmed: isCopied,
                    action: onCopy
                )

                HimalayaIconButton(
                    systemImage: "xmark",
                    helpText: l10n.logsCloseDetailHelp,
                    action: onClose
                )
            }

            Text(verbatim: entry.message)
                .font(.system(size: 11.5, weight: .regular, design: .monospaced))
                .foregroundStyle(HimalayaColor.textPrimary(isDark))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(HimalayaColor.inputSurface(isDark), in: shape)
        .overlay(shape.strokeBorder(HimalayaColor.borderSubtle(isDark), lineWidth: 1))
    }

    private static func badgeTone(for level: AppLogLevel) -> HimalayaBadgeTone {
        switch level {
        case .debug: return .neutral
        case .info: return .accent
        case .warning: return .amber
        case .error: return .red
        }
    }
}
