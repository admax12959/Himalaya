import HimalayaCore
import HimalayaDesign
import SwiftUI

private enum TargetSheetTab: String, CaseIterable, Hashable, Sendable {
    case presets
    case custom
}

private struct SheetCategoryFilterItem: Identifiable, Sendable, Equatable {
    let id: ProbeCategoryFilter
    let title: String

    nonisolated init(id: ProbeCategoryFilter, title: String) {
        self.id = id
        self.title = title
    }
}

/// Dual-tab Probe Target Catalog Sheet backed by `HimalayaSheetChrome`:
/// - Tab 1: Preset & Custom Library (search + category chips + batch enable + native switch + edit/delete).
/// - Tab 2: Create / Edit Custom Endpoint (auto `https://` + 350ms Coyote validation + preset duplicate 1-click enable + Header-Only preflight).
internal struct ProbeTargetCatalogSheet: View {
    @Bindable var sentinel: ProxySentinelViewModel
    let l10n: L10n
    let onClose: @MainActor () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var activeTab: TargetSheetTab = .presets
    @State private var libraryFilter: ProbeCategoryFilter = .all
    @State private var searchText: String = ""

    // Custom editor draft state
    @State private var editingTargetID: String? = nil
    @State private var draftName: String = ""
    @State private var draftURL: String = ""
    @State private var draftCategory: ProbeCategory = .custom
    @State private var urlValidationVisible: Bool = false
    @State private var urlValidationTask: Task<Void, Never>? = nil
    @FocusState private var isURLFieldFocused: Bool

    var body: some View {
        let isDark = colorScheme == .dark
        let allTargets = sentinel.allTargets
        let enabledCount = sentinel.enabledTargets.count
        let sheetTitle = (activeTab == .custom && editingTargetID != nil)
            ? l10n.sentinelTargetEditTitle
            : l10n.sentinelTargetSheetTitle

        let tabOptions: [HimalayaSegmentedOption<TargetSheetTab>] = [
            HimalayaSegmentedOption(.presets, title: "\(l10n.sentinelTargetSheetTabPresets) (\(allTargets.count))"),
            HimalayaSegmentedOption(
                .custom,
                title: editingTargetID == nil ? l10n.sentinelTargetSheetTabCustom : l10n.sentinelTargetEditTitle
            )
        ]

        HimalayaSheetChrome(
            title: sheetTitle,
            systemImage: "checklist",
            iconTone: .accent,
            size: .editor,
            cancelTitle: l10n.close,
            closeHelpText: l10n.close,
            onClose: onClose,
            leadingFooter: {
                HimalayaSecondaryButton(
                    l10n.sentinelTargetResetPresets,
                    systemImage: "arrow.counterclockwise"
                ) {
                    sentinel.resetDefaultTargets()
                    resetDraft()
                }
            },
            primaryFooter: { EmptyView() }
        ) {
            // Top Tab Bar + Enabled Counter
            HStack(spacing: 10) {
                HimalayaSegmentedControl(options: tabOptions, selection: $activeTab)

                Spacer(minLength: 8)

                Text(verbatim: "\(enabledCount) / \(allTargets.count)")
                    .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(HimalayaColor.textTertiary(isDark))
            }

            switch activeTab {
            case .presets:
                presetLibraryBody(allTargets: allTargets, isDark: isDark)
            case .custom:
                customEditorBody(allTargets: allTargets, isDark: isDark)
            }
        }
        .onChange(of: activeTab) { _, nextTab in
            if nextTab == .presets {
                editingTargetID = nil
                sentinel.resetPreflightState()
            }
        }
        .onDisappear {
            urlValidationTask?.cancel()
            urlValidationTask = nil
            sentinel.resetPreflightState()
        }
    }

    // MARK: - Tab 1: Preset & Custom Library

    @ViewBuilder
    private func presetLibraryBody(allTargets: [ProbeTarget], isDark: Bool) -> some View {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let hasCustom = allTargets.contains { $0.category == .custom }
        let filterCategories: [ProbeCategoryFilter] = hasCustom
            ? [.all, .ai, .dev, .general, .custom]
            : [.all, .ai, .dev, .general]
        let filterItems: [SheetCategoryFilterItem] = filterCategories.map {
            SheetCategoryFilterItem(id: $0, title: l10n.sentinelCategoryFilterTitle($0))
        }
        let filteredTargets = allTargets.filter { target in
            guard libraryFilter.matches(target.category) else { return false }
            guard !query.isEmpty else { return true }
            return target.name.lowercased().contains(query) || target.urlString.lowercased().contains(query)
        }
        let hasDisabledInCategory = libraryFilter != .all
            && allTargets.contains { libraryFilter.matches($0.category) && !$0.isEnabled }
        let sheetL10n = l10n

        let onSelectFilter: @MainActor @Sendable (ProbeCategoryFilter) -> Void = { filter in
            libraryFilter = filter
        }
        let onToggle: @MainActor @Sendable (String) -> Void = { id in
            sentinel.toggleTargetEnabled(id: id)
        }
        let onEdit: @MainActor @Sendable (ProbeTarget) -> Void = { target in
            beginEditing(target)
        }
        let onDelete: @MainActor @Sendable (String) -> Void = { id in
            sentinel.deleteCustomTarget(id: id)
        }

        let currentFilter = libraryFilter
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                HStack(spacing: 4) {
                    ForEach(filterItems) { @Sendable item in
                        SheetFilterChipButton(
                            item: item,
                            isSelected: currentFilter == item.id,
                            isDark: isDark,
                            onSelect: onSelectFilter
                        )
                    }
                }

                Spacer(minLength: 6)

                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(HimalayaColor.textTertiary(isDark))
                        .accessibilityHidden(true)
                    TextField(l10n.sentinelTargetSearchPlaceholder, text: $searchText)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12))
                        .foregroundStyle(HimalayaColor.textPrimary(isDark))
                        .autocorrectionDisabled(true)
                        .accessibilityLabel(l10n.sentinelTargetSearchPlaceholder)
                }
                .padding(.horizontal, 9)
                .frame(width: 170, height: 30)
                .background(
                    HimalayaColor.inputSurface(isDark),
                    in: RoundedRectangle(cornerRadius: HimalayaRadius.control, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: HimalayaRadius.control, style: .continuous)
                        .strokeBorder(HimalayaColor.borderControl(isDark), lineWidth: 1)
                )

                if hasDisabledInCategory {
                    HimalayaSecondaryButton(l10n.sentinelTargetEnableAllInCategory) {
                        for target in allTargets where libraryFilter.matches(target.category) && !target.isEnabled {
                            sentinel.toggleTargetEnabled(id: target.id)
                        }
                    }
                }
            }

            ConcentricCard {
                if filteredTargets.isEmpty {
                    VStack(spacing: 10) {
                        Text(l10n.sentinelNoTargetsInCategory)
                            .font(.system(size: 12))
                            .foregroundStyle(HimalayaColor.textSecondary(isDark))
                            .multilineTextAlignment(.center)
                        HimalayaSecondaryButton(l10n.sentinelTargetSheetTabCustom, systemImage: "plus") {
                            resetDraft()
                            activeTab = .custom
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 20)
                } else {
                    VStack(spacing: 0) {
                        ForEach(filteredTargets) { @Sendable target in
                            CatalogLibraryRowView(
                                target: target,
                                isFirst: target.id == filteredTargets.first?.id,
                                categoryLabel: sheetL10n.sentinelCategoryTitle(target.category),
                                editHelp: sheetL10n.sentinelTargetEditHelp,
                                deleteHelp: sheetL10n.sentinelDeleteTargetHelp,
                                isDark: isDark,
                                onToggle: onToggle,
                                onEdit: onEdit,
                                onDelete: onDelete
                            )
                        }
                    }
                }
            }
        }
    }

    // MARK: - Tab 2: Create / Edit Custom HTTPS Target (Coyote 350ms + Duplicate Guard + Header-Only Preflight)

    @ViewBuilder
    private func customEditorBody(allTargets: [ProbeTarget], isDark: Bool) -> some View {
        let trimmedURL = draftURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let validatedURL = ProbeTarget.validateHTTPSURLString(trimmedURL)
        let isValidURL = (validatedURL != nil)
        let showURLError = urlValidationVisible && !trimmedURL.isEmpty && !isValidURL
        let normalizedHost = validatedURL?.host?.lowercased()
        let duplicateTarget: ProbeTarget? = {
            guard let normalizedHost else { return nil }
            return allTargets.first { target in
                target.id != editingTargetID && target.hostLabel == normalizedHost
            }
        }()
        let canSave = isValidURL && duplicateTarget == nil
        let categoryOptions: [HimalayaSegmentedOption<ProbeCategory>] = ProbeCategory.allCases.map {
            HimalayaSegmentedOption($0, title: l10n.sentinelCategoryTitle($0))
        }

        VStack(alignment: .leading, spacing: 12) {
            ConcentricCard {
                VStack(alignment: .leading, spacing: 0) {
                    LabeledRow(l10n.sentinelTargetURLLabel, helpText: l10n.sentinelTargetInvalidURL) {
                        TextField("api.deepseek.com", text: $draftURL)
                            .autocorrectionDisabled(true)
                            .font(.system(size: 12.5, design: .monospaced))
                            .himalayaInputChrome(isError: showURLError, isWarning: duplicateTarget != nil)
                            .focused($isURLFieldFocused)
                            .frame(width: 280)
                            .accessibilityLabel(l10n.sentinelTargetURLLabel)
                            .onSubmit {
                                urlValidationVisible = true
                            }
                    }

                    if showURLError {
                        Text(l10n.sentinelTargetInvalidURL)
                            .font(.system(size: 11.5))
                            .foregroundStyle(HimalayaColor.statusRed(isDark))
                            .padding(.horizontal, 4)
                            .padding(.bottom, 8)
                    }

                    if let dup = duplicateTarget {
                        let dupShape = RoundedRectangle(cornerRadius: 8, style: .continuous)
                        let amber = HimalayaColor.statusAmber(isDark)
                        HStack(spacing: 8) {
                            Text(l10n.sentinelTargetDuplicatePresetHint(name: dup.name))
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(amber)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            HimalayaSecondaryButton(l10n.sentinelTargetEnableExistingPreset) {
                                if !dup.isEnabled {
                                    sentinel.toggleTargetEnabled(id: dup.id)
                                }
                                resetDraft()
                                activeTab = .presets
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(amber.opacity(isDark ? 0.14 : 0.09), in: dupShape)
                        .overlay(dupShape.strokeBorder(amber.opacity(0.32), lineWidth: 1))
                        .padding(.horizontal, 4)
                        .padding(.bottom, 8)
                    }

                    HimalayaRowDivider()

                    LabeledRow(l10n.sentinelTargetNameLabel) {
                        TextField("DeepSeek API", text: $draftName)
                            .autocorrectionDisabled(true)
                            .himalayaInputChrome()
                            .frame(width: 280)
                            .accessibilityLabel(l10n.sentinelTargetNameLabel)
                    }

                    HimalayaRowDivider()

                    LabeledRow(l10n.sentinelTargetCategoryLabel) {
                        HimalayaSegmentedControl(
                            options: categoryOptions,
                            selection: $draftCategory
                        )
                    }
                }
            }

            // Header-Only Preflight Result Strip
            preflightResultBanner(isDark: isDark)

            // Bottom Actions: Test Now | Back to Presets + Save
            HStack(spacing: 8) {
                HimalayaSecondaryButton(
                    sentinel.preflightState.isProbing
                        ? l10n.sentinelTargetPreflightTesting
                        : l10n.sentinelTargetPreflightButton,
                    systemImage: "waveform.path.ecg",
                    isLoading: sentinel.preflightState.isProbing,
                    isDisabled: !isValidURL
                ) {
                    urlValidationVisible = true
                    sentinel.preflightCustomTarget(urlString: draftURL)
                }

                Spacer(minLength: 8)

                HimalayaSecondaryButton(l10n.sentinelTargetSheetTabPresets) {
                    resetDraft()
                    activeTab = .presets
                }

                HimalayaPrimaryButton(
                    editingTargetID == nil ? l10n.sentinelTargetAddButton : l10n.sentinelTargetSaveChanges,
                    systemImage: editingTargetID == nil ? "plus" : "checkmark",
                    isDisabled: !canSave
                ) {
                    urlValidationVisible = true
                    saveDraft()
                }
            }
        }
        .onChange(of: draftURL) { _, newValue in
            sentinel.resetPreflightState()
            urlValidationVisible = false
            urlValidationTask?.cancel()

            let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if editingTargetID == nil {
                let lower = trimmed.lowercased()
                if lower.contains("deepseek") || lower.contains("groq") || lower.contains("mistral")
                    || lower.contains("cohere") || lower.contains("x.ai") || lower.contains("perplexity")
                {
                    draftCategory = .ai
                }
            }
            guard !trimmed.isEmpty else { return }
            urlValidationTask = Task { @MainActor in
                do {
                    try await Task.sleep(for: .milliseconds(350))
                } catch {
                    return
                }
                guard !Task.isCancelled else { return }
                urlValidationVisible = true
            }
        }
        .onChange(of: isURLFieldFocused) { _, focused in
            if !focused && !trimmedURL.isEmpty {
                urlValidationVisible = true
            }
        }
    }

    @ViewBuilder
    private func preflightResultBanner(isDark: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        switch sentinel.preflightState {
        case .idle:
            EmptyView()

        case .probing:
            Text(l10n.sentinelTargetPreflightTesting)
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(HimalayaColor.textSecondary(isDark))
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(HimalayaColor.segmentedTrack(isDark), in: shape)
                .overlay(shape.strokeBorder(HimalayaColor.borderSubtle(isDark), lineWidth: 1))

        case .completed(let sample):
            let ok = sample.status.isHealthyOrDegradedReachable
            let tint = ok ? HimalayaColor.statusGreen(isDark) : HimalayaColor.statusAmber(isDark)
            let msg: String = if ok {
                l10n.sentinelTargetPreflightSuccess(
                    statusCode: sample.httpStatusCode ?? 200,
                    latencyMs: sample.latencyMs ?? 1
                )
            } else {
                l10n.sentinelTargetPreflightFailed(
                    detail: sample.detail ?? l10n.sentinelStatusUnreachable
                )
            }
            Text(verbatim: msg)
                .font(.system(size: 12, weight: .medium, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(tint)
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(tint.opacity(isDark ? 0.14 : 0.09), in: shape)
                .overlay(shape.strokeBorder(tint.opacity(0.32), lineWidth: 1))

        case .failed(let detail):
            let amber = HimalayaColor.statusAmber(isDark)
            Text(l10n.sentinelTargetPreflightFailed(detail: detail))
                .font(.system(size: 12, weight: .medium, design: .monospaced))
                .foregroundStyle(amber)
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(amber.opacity(isDark ? 0.14 : 0.09), in: shape)
                .overlay(shape.strokeBorder(amber.opacity(0.32), lineWidth: 1))
        }
    }

    // MARK: - Draft Actions

    private func beginEditing(_ target: ProbeTarget) {
        editingTargetID = target.id
        draftName = target.name
        draftURL = target.urlString
        draftCategory = target.category
        urlValidationVisible = false
        sentinel.resetPreflightState()
        withAnimation(HimalayaMotion.fast(reduceMotion: reduceMotion)) {
            activeTab = .custom
        }
    }

    private func saveDraft() {
        let succeeded: Bool
        if let id = editingTargetID {
            succeeded = sentinel.updateCustomTarget(
                id: id,
                name: draftName,
                urlString: draftURL,
                category: draftCategory
            )
        } else {
            succeeded = sentinel.addCustomTarget(
                name: draftName,
                urlString: draftURL,
                category: draftCategory
            )
        }
        if succeeded {
            resetDraft()
            withAnimation(HimalayaMotion.fast(reduceMotion: reduceMotion)) {
                activeTab = .presets
            }
        }
    }

    private func resetDraft() {
        editingTargetID = nil
        draftName = ""
        draftURL = ""
        draftCategory = .custom
        urlValidationVisible = false
        urlValidationTask?.cancel()
        urlValidationTask = nil
        sentinel.resetPreflightState()
    }
}

// MARK: - Library Row (Native Switch + Edit / Delete for Custom Targets)

private struct CatalogLibraryRowView: View {
    let target: ProbeTarget
    let isFirst: Bool
    let categoryLabel: String
    let editHelp: String
    let deleteHelp: String
    let isDark: Bool
    let onToggle: @MainActor @Sendable (String) -> Void
    let onEdit: @MainActor @Sendable (ProbeTarget) -> Void
    let onDelete: @MainActor @Sendable (String) -> Void

    @State private var localEnabled: Bool

    nonisolated init(
        target: ProbeTarget,
        isFirst: Bool,
        categoryLabel: String,
        editHelp: String,
        deleteHelp: String,
        isDark: Bool,
        onToggle: @escaping @MainActor @Sendable (String) -> Void,
        onEdit: @escaping @MainActor @Sendable (ProbeTarget) -> Void,
        onDelete: @escaping @MainActor @Sendable (String) -> Void
    ) {
        self.target = target
        self.isFirst = isFirst
        self.categoryLabel = categoryLabel
        self.editHelp = editHelp
        self.deleteHelp = deleteHelp
        self.isDark = isDark
        self.onToggle = onToggle
        self.onEdit = onEdit
        self.onDelete = onDelete
        self._localEnabled = State(initialValue: target.isEnabled)
    }

    var body: some View {
        VStack(spacing: 0) {
            if !isFirst {
                HimalayaRowDivider()
            }

            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(verbatim: target.name)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(HimalayaColor.textPrimary(isDark))
                            .lineLimit(1)
                        Text(verbatim: categoryLabel)
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(HimalayaColor.textTertiary(isDark))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(HimalayaColor.segmentedTrack(isDark), in: Capsule())
                    }
                    Text(verbatim: target.urlString)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(HimalayaColor.textTertiary(isDark))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                HStack(spacing: 4) {
                    if !target.isBuiltIn {
                        HimalayaIconButton(
                            systemImage: "pencil",
                            helpText: editHelp
                        ) {
                            onEdit(target)
                        }
                        HimalayaIconButton(
                            systemImage: "trash",
                            helpText: deleteHelp
                        ) {
                            onDelete(target.id)
                        }
                    }

                    Toggle(target.name, isOn: $localEnabled)
                        .labelsHidden()
                        .toggleStyle(HimalayaSwitchToggleStyle())
                        .accessibilityLabel(target.name)
                }
            }
            .padding(.horizontal, 4)
            .frame(minHeight: HimalayaControlHeight.rowMin)
        }
        .onChange(of: target.isEnabled) { _, newValue in
            if localEnabled != newValue {
                localEnabled = newValue
            }
        }
        .onChange(of: localEnabled) { _, newValue in
            if target.isEnabled != newValue {
                onToggle(target.id)
            }
        }
    }
}

private struct SheetFilterChipButton: View {
    let item: SheetCategoryFilterItem
    let isSelected: Bool
    let isDark: Bool
    let onSelect: @MainActor @Sendable (ProbeCategoryFilter) -> Void

    @Environment(\.himalayaTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false
    @State private var isKeyboardFocused = false
    @FocusState private var isFocused: Bool

    nonisolated init(
        item: SheetCategoryFilterItem,
        isSelected: Bool,
        isDark: Bool,
        onSelect: @escaping @MainActor @Sendable (ProbeCategoryFilter) -> Void
    ) {
        self.item = item
        self.isSelected = isSelected
        self.isDark = isDark
        self.onSelect = onSelect
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)

        Button {
            HimalayaHaptics.snap()
            onSelect(item.id)
        } label: {
            Text(verbatim: item.title)
                .font(.system(size: 12, weight: isSelected ? .semibold : .medium))
                .foregroundStyle(isSelected ? theme.accent : HimalayaColor.textSecondary(isDark))
                .lineLimit(1)
                .padding(.horizontal, 9)
                .frame(height: 28)
                .background(
                    isSelected
                        ? theme.accent.opacity(isDark ? 0.16 : 0.11)
                        : (isHovered ? HimalayaColor.hoverNeutral(isDark) : HimalayaColor.segmentedTrack(isDark)),
                    in: shape
                )
                .overlay(
                    ZStack {
                        shape.strokeBorder(
                            isSelected ? theme.accent.opacity(0.32) : HimalayaColor.borderSubtle(isDark),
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
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: isSelected)
        .onHover { isHovered = $0 }
        .onChange(of: isFocused) { _, focused in
            isKeyboardFocused = focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()
        }
    }
}
