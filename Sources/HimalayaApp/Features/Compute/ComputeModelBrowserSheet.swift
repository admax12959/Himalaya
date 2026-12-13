import AppKit
import HimalayaCore
import HimalayaDesign
import SwiftUI

// MARK: - Candidate & Local Row Models

private enum ComputeBrowserCandidate: Equatable, Sendable {
    case builtIn(ComputeModelSpec)
    case custom(repoID: String, displayName: String, discoveryItem: ComputeHFModelSearchItem?)

    var isCustom: Bool {
        if case .custom = self { return true }
        return false
    }

    var repoID: String? {
        switch self {
        case .builtIn(let spec): spec.hfRepoID
        case .custom(let repoID, _, _): repoID
        }
    }

    var displayName: String {
        switch self {
        case .builtIn(let spec): spec.displayName
        case .custom(_, let displayName, _): displayName
        }
    }

    var knownGated: Bool {
        switch self {
        case .builtIn(let spec): spec.requiresHFToken
        case .custom(_, _, let item): item?.isGated ?? false
        }
    }

    var discoveryItem: ComputeHFModelSearchItem? {
        if case .custom(_, _, let item) = self { return item }
        return nil
    }

    func matches(builtInID: String) -> Bool {
        if case .builtIn(let spec) = self { return spec.id == builtInID }
        return false
    }

    func matches(customRepoID: String) -> Bool {
        guard case .custom(let repo, _, _) = self else { return false }
        let k1 = CanonicalHFRepoID.cacheKey(repo) ?? repo.lowercased()
        let k2 = CanonicalHFRepoID.cacheKey(customRepoID) ?? customRepoID.lowercased()
        return k1 == k2
    }
}

private enum ComputeModelBrowserWidthBand: Equatable, Sendable {
    case narrow, hysteresis, wide

    nonisolated static func classify(_ width: Double) -> Self {
        if width < 640 { return .narrow }
        if width > 664 { return .wide }
        return .hysteresis
    }
}

private struct ComputeBrowserLocalRow: Identifiable, Sendable, Equatable {
    enum Kind: Sendable, Equatable {
        case builtIn(ComputeModelSpec)
        case custom(ComputeCustomModelEntry)
    }
    let id: String
    let kind: Kind
    let title: String
    let subtitle: String?
    let isCurrentActive: Bool
    let isSelectedCandidate: Bool
    let isFavorite: Bool
    let isGated: Bool
    let isReasoning: Bool
}

// MARK: - Unified Spotlight Model Explorer & Hot-Swap Sheet

struct ComputeModelBrowserSheet: View {
    let isHotSwap: Bool
    @Bindable var viewModel: ComputeViewModel
    let l10n: L10n

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.himalayaTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var searchText = ""
    @State private var selectedCategory: HFModelCatalogCategory = .myModels
    @State private var selectedSort: HFModelCatalogSort = .trending
    @State private var selectedQuantization: QuantizationPreset = .auto
    @State private var selectedContextLength: ComputeContextLengthOption = .auto
    @State private var selectedCandidate: ComputeBrowserCandidate?
    @State private var confirmedUnknownVRAM = false
    @State private var isNarrowLayout = false
    @State private var isRepoCopied = false
    @State private var copyResetTask: Task<Void, Never>?
    @FocusState private var isSearchFocused: Bool

    var body: some View {
        let isDark = colorScheme == .dark
        let increasedContrast = colorSchemeContrast == .increased
        let accent = theme.accent
        let green = HimalayaColor.statusGreen(isDark)
        let dividerColor = HimalayaColor.borderSubtle(isDark, increasedContrast: increasedContrast)

        let baseConfig = isHotSwap ? viewModel.effectiveExecutionConfig : viewModel.draftConfig
        let recipe = baseConfig.recipe
        let categories = HFModelCatalogCategory.categories(for: recipe)
        let effectiveQuant: QuantizationPreset = (recipe == .llm) ? selectedQuantization : baseConfig.quantization
        let effectiveContext: ComputeContextLengthOption = (recipe == .llm) ? selectedContextLength : baseConfig.contextLength
        let isBusy = isHotSwap ? viewModel.isModelHotSwapInFlight : viewModel.pipelineMachine.isBusy

        let targetGPU: ColabAccelerator = isHotSwap
            ? (viewModel.activeAllocationAccelerator ?? baseConfig.accelerator)
            : baseConfig.accelerator
        let targetVRAMCapacityGB: Double = isHotSwap
            ? viewModel.effectiveHotSwapVRAMCapacityGB
            : (baseConfig.effectiveRequire80GB ? targetGPU.usableVRAMGiB : targetGPU.conservativeUsableVRAMGiB)
        let roundedVRAMGB = max(1, Int(targetVRAMCapacityGB.rounded()))

        let trimmedQuery = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let directCanonicalRepo = CanonicalHFRepoID.normalize(trimmedQuery)

        let pendingSwapTarget = resolvedSwapTarget(baseConfig: baseConfig, effectiveQuant: effectiveQuant, effectiveContext: effectiveContext)
        let pendingKnownGated = selectedCandidate?.knownGated ?? false
        let rawHotSwapVerdict = (isHotSwap && pendingSwapTarget != nil)
            ? viewModel.evaluateModelSwap(pendingSwapTarget!, confirmedUnknownVRAM: false, knownGated: pendingKnownGated)
            : nil
        let hotSwapVerdict: ComputeModelSwapVRAMVerdict? = if case .requiresUnknownVRAMConfirmation(let estimate) = rawHotSwapVerdict, confirmedUnknownVRAM {
            .allowed(estimate)
        } else {
            rawHotSwapVerdict
        }

        let draftEval = (!isHotSwap ? evaluateDraftCandidate(baseConfig: baseConfig, effectiveQuant: effectiveQuant, effectiveContext: effectiveContext) : nil)
        let isPrimaryDisabled: Bool = if isHotSwap {
            !(hotSwapVerdict?.isAllowed == true) || isBusy
        } else {
            selectedCandidate == nil || isBusy
        }

        HimalayaSheetChrome(
            title: isHotSwap ? l10n.computeModelBrowserHotSwapTitle : l10n.computeModelBrowserTitle,
            systemImage: isHotSwap ? "arrow.triangle.2.circlepath" : "square.stack.3d.up",
            iconTone: .accent,
            size: .browser,
            cancelTitle: l10n.cancel,
            closeHelpText: l10n.close,
            scrollsBody: false,
            onClose: { viewModel.dismissActiveSheet() },
            subheader: {
                VStack(alignment: .leading, spacing: 9) {
                    searchAndSortBar(
                        recipe: recipe,
                        trimmedQuery: trimmedQuery,
                        directCanonicalRepo: directCanonicalRepo,
                        isDark: isDark,
                        increasedContrast: increasedContrast,
                        accent: accent,
                        isBusy: isBusy
                    )
                    categoryPillBar(
                        categories: categories,
                        recipe: recipe,
                        isDark: isDark,
                        accent: accent
                    )
                }
            },
            leadingFooter: {
                footerLeadingContent(
                    baseConfig: baseConfig,
                    targetGPU: targetGPU,
                    roundedVRAMGB: roundedVRAMGB,
                    isDark: isDark,
                    green: green,
                    isBusy: isBusy
                )
            },
            primaryFooter: {
                HimalayaPrimaryButton(
                    isHotSwap ? l10n.computeHotSwapActionButton : l10n.computeModelBrowserUseModelAction,
                    systemImage: isHotSwap ? "arrow.triangle.2.circlepath" : "checkmark",
                    isDisabled: isPrimaryDisabled
                ) {
                    commitSelection(
                        baseConfig: baseConfig,
                        effectiveQuant: effectiveQuant,
                        effectiveContext: effectiveContext,
                        pendingSwapTarget: pendingSwapTarget,
                        pendingKnownGated: pendingKnownGated
                    )
                }
                .keyboardShortcut(.defaultAction)
            }
        ) {
            Group {
                if isNarrowLayout {
                    VStack(spacing: 0) {
                        catalogListPane(
                            recipe: recipe,
                            baseConfig: baseConfig,
                            trimmedQuery: trimmedQuery,
                            directCanonicalRepo: directCanonicalRepo,
                            isDark: isDark,
                            accent: accent,
                            green: green,
                            isBusy: isBusy
                        )
                        .frame(maxWidth: .infinity, maxHeight: .infinity)

                        Rectangle().fill(dividerColor).frame(height: 1)

                        detailInspectorPane(
                            recipe: recipe,
                            baseConfig: baseConfig,
                            effectiveQuant: effectiveQuant,
                            effectiveContext: effectiveContext,
                            hotSwapVerdict: hotSwapVerdict,
                            rawHotSwapVerdict: rawHotSwapVerdict,
                            draftEval: draftEval,
                            vramCapacityGB: targetVRAMCapacityGB,
                            isDark: isDark,
                            accent: accent,
                            green: green,
                            isBusy: isBusy
                        )
                        .frame(maxWidth: .infinity)
                        .frame(maxHeight: 224)
                    }
                } else {
                    HStack(spacing: 0) {
                        catalogListPane(
                            recipe: recipe,
                            baseConfig: baseConfig,
                            trimmedQuery: trimmedQuery,
                            directCanonicalRepo: directCanonicalRepo,
                            isDark: isDark,
                            accent: accent,
                            green: green,
                            isBusy: isBusy
                        )
                        .frame(minWidth: 340, maxWidth: .infinity, maxHeight: .infinity)

                        Rectangle().fill(dividerColor).frame(width: 1)

                        detailInspectorPane(
                            recipe: recipe,
                            baseConfig: baseConfig,
                            effectiveQuant: effectiveQuant,
                            effectiveContext: effectiveContext,
                            hotSwapVerdict: hotSwapVerdict,
                            rawHotSwapVerdict: rawHotSwapVerdict,
                            draftEval: draftEval,
                            vramCapacityGB: targetVRAMCapacityGB,
                            isDark: isDark,
                            accent: accent,
                            green: green,
                            isBusy: isBusy
                        )
                        .frame(width: 292)
                        .frame(maxHeight: .infinity)
                    }
                }
            }
            .onGeometryChange(for: ComputeModelBrowserWidthBand.self) { @Sendable proxy in
                ComputeModelBrowserWidthBand.classify(Double(proxy.size.width))
            } action: { band in
                switch band {
                case .narrow:
                    if !isNarrowLayout { isNarrowLayout = true }
                case .wide:
                    if isNarrowLayout { isNarrowLayout = false }
                case .hysteresis:
                    break
                }
            }
        }
        .onAppear {
            let config = isHotSwap ? viewModel.effectiveExecutionConfig : viewModel.draftConfig
            selectedQuantization = config.quantization
            selectedContextLength = config.effectiveContextLengthPreset
            confirmedUnknownVRAM = false
            selectedCandidate = initialCandidate(for: config)
            if let repo = selectedCandidate?.repoID, selectedCandidate?.isCustom == true {
                viewModel.ensureCustomModelMetadataLoaded(repoID: repo, recipe: config.recipe)
            }
            viewModel.prefetchMissingCustomModelMetadata(for: config.recipe)
            isSearchFocused = true
        }
        .onDisappear {
            copyResetTask?.cancel()
            copyResetTask = nil
            viewModel.clearModelBrowserState()
        }
        .onChange(of: selectedQuantization) { _, _ in
            confirmedUnknownVRAM = false
        }
        .onChange(of: selectedContextLength) { _, _ in
            confirmedUnknownVRAM = false
        }
        .onChange(of: searchText) { _, next in
            let trimmed = next.trimmingCharacters(in: .whitespacesAndNewlines)
            if let canonical = CanonicalHFRepoID.normalize(trimmed) {
                viewModel.ensureCustomModelMetadataLoaded(repoID: canonical, recipe: recipe)
            }
            if !selectedCategory.isLocalOnly {
                viewModel.loadModelBrowserCatalog(
                    recipe: recipe,
                    category: selectedCategory,
                    sort: selectedSort,
                    query: trimmed,
                    debounceMs: 250
                )
            }
        }
    }

    // MARK: - Subheader: Spotlight Search Bar + Sort + Category Pills

    private func searchAndSortBar(
        recipe: ComputeRecipe,
        trimmedQuery: String,
        directCanonicalRepo: String?,
        isDark: Bool,
        increasedContrast: Bool,
        accent: Color,
        isBusy: Bool
    ) -> some View {
        let searchShape = RoundedRectangle(cornerRadius: HimalayaRadius.control, style: .continuous)
        let border = HimalayaColor.borderControl(isDark, increasedContrast: increasedContrast)

        return HStack(spacing: 8) {
            HStack(spacing: 7) {
                HimalayaIcon("magnifyingglass", size: 12.5)
                    .foregroundStyle(HimalayaColor.textTertiary(isDark))
                    .accessibilityHidden(true)

                TextField(l10n.computeModelBrowserSearchPlaceholder, text: $searchText)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13))
                    .foregroundStyle(HimalayaColor.textPrimary(isDark))
                    .focused($isSearchFocused)
                    .disabled(isBusy)
                    .accessibilityLabel(l10n.computeModelBrowserSearchPlaceholder)
                    .onSubmit {
                        handleSearchSubmit(recipe: recipe, trimmedQuery: trimmedQuery, directCanonicalRepo: directCanonicalRepo)
                    }

                if viewModel.isLoadingModelBrowser && !selectedCategory.isLocalOnly {
                    LeadingIndicatorSlot(
                        idleContent: .none,
                        isLoading: true,
                        isConfirmed: false,
                        checkmarkColor: HimalayaColor.statusGreen(isDark),
                        spinnerTint: accent
                    )
                }

                if !searchText.isEmpty {
                    Button {
                        HimalayaHaptics.tap()
                        searchText = ""
                        if !selectedCategory.isLocalOnly {
                            viewModel.loadModelBrowserCatalog(recipe: recipe, category: selectedCategory, sort: selectedSort, query: "", debounceMs: 0)
                        }
                    } label: {
                        HimalayaIcon("xmark.circle.fill", size: 13)
                            .foregroundStyle(HimalayaColor.textTertiary(isDark))
                            .frame(width: 22, height: 22)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(l10n.computeModelBrowserClearSearchHelp)
                    .accessibilityLabel(l10n.computeModelBrowserClearSearchHelp)
                }
            }
            .padding(.horizontal, 10)
            .frame(height: HimalayaControlHeight.standard)
            .background(HimalayaColor.inputSurface(isDark), in: searchShape)
            .overlay(
                ZStack {
                    searchShape.strokeBorder(border, lineWidth: 1)
                    HimalayaFocusRing(shape: searchShape, isVisible: isSearchFocused)
                }
                .allowsHitTesting(false)
            )
            .focusEffectDisabled()

            if !selectedCategory.isLocalOnly {
                sortMenuControl(recipe: recipe, trimmedQuery: trimmedQuery, isDark: isDark, increasedContrast: increasedContrast)
            }
        }
    }

    private func sortMenuControl(
        recipe: ComputeRecipe,
        trimmedQuery: String,
        isDark: Bool,
        increasedContrast: Bool
    ) -> some View {
        let shape = RoundedRectangle(cornerRadius: HimalayaRadius.control, style: .continuous)
        let currentSort = selectedSort
        let currentCategory = selectedCategory
        let sortL10n = l10n
        return Menu {
            ForEach(HFModelCatalogSort.allCases) { @Sendable sortOption in
                let optionTitle = sortL10n.computeModelBrowserSortLabel(sortOption)
                let isCurrentOption = (currentSort == sortOption)
                Button {
                    guard selectedSort != sortOption else { return }
                    HimalayaHaptics.tap()
                    selectedSort = sortOption
                    viewModel.loadModelBrowserCatalog(
                        recipe: recipe,
                        category: currentCategory,
                        sort: sortOption,
                        query: trimmedQuery,
                        debounceMs: 0
                    )
                } label: {
                    if isCurrentOption {
                        Label(optionTitle, systemImage: "checkmark")
                    } else {
                        Text(optionTitle)
                    }
                }
            }
        } label: {
            HStack(spacing: 5) {
                HimalayaIcon("arrow.up.arrow.down", size: 11)
                    .foregroundStyle(HimalayaColor.textSecondary(isDark))
                    .accessibilityHidden(true)
                Text(l10n.computeModelBrowserSortLabel(selectedSort))
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(HimalayaColor.textPrimary(isDark))
                    .lineLimit(1)
                HimalayaIcon("chevron.down", size: 9)
                    .foregroundStyle(HimalayaColor.textTertiary(isDark))
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 10)
            .frame(height: HimalayaControlHeight.standard)
            .background(HimalayaColor.controlSurface(isDark), in: shape)
            .overlay(
                shape.strokeBorder(HimalayaColor.borderControl(isDark, increasedContrast: increasedContrast), lineWidth: 1)
                    .allowsHitTesting(false)
            )
            .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .buttonStyle(HimalayaPressButtonStyle())
        .help(l10n.computeModelBrowserSortHelp)
        .accessibilityLabel("\(l10n.computeModelBrowserSortHelp): \(l10n.computeModelBrowserSortLabel(selectedSort))")
    }

    private func categoryPillBar(
        categories: [HFModelCatalogCategory],
        recipe: ComputeRecipe,
        isDark: Bool,
        accent: Color
    ) -> some View {
        let trimmedQuery = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let currentCategory = selectedCategory
        let isReduceMotion = reduceMotion
        let catL10n = l10n
        return HimalayaScrollView(.horizontal, indicators: .hidden) {
            HStack(spacing: 6) {
                ForEach(categories) { @Sendable category in
                    let isSelected = (currentCategory == category)
                    let label = catL10n.computeModelBrowserCategoryLabel(category, recipe: recipe)
                    let icon = Self.categoryIcon(for: category)
                    ComputeBrowserCategoryPill(
                        title: label,
                        systemImage: icon,
                        isSelected: isSelected,
                        isDark: isDark,
                        accent: accent,
                        reduceMotion: isReduceMotion
                    ) {
                        selectCategory(category, recipe: recipe, query: trimmedQuery)
                    }
                }
            }
            .padding(.vertical, 1)
        }
        .frame(height: 28)
    }

    // MARK: - Left Pane: Catalog List (Local My Models + Live HF Discovery)

    private func catalogListPane(
        recipe: ComputeRecipe,
        baseConfig: ComputeDraftConfig,
        trimmedQuery: String,
        directCanonicalRepo: String?,
        isDark: Bool,
        accent: Color,
        green: Color,
        isBusy: Bool
    ) -> some View {
        HimalayaScrollView(.vertical, indicators: .overlay) {
            LazyVStack(alignment: .leading, spacing: 8) {
                if let directRepo = directCanonicalRepo {
                    directRepoCard(repoID: directRepo, recipe: recipe, isDark: isDark, accent: accent, isBusy: isBusy)
                }

                if selectedCategory.isLocalOnly {
                    myModelsListContent(
                        recipe: recipe,
                        baseConfig: baseConfig,
                        trimmedQuery: trimmedQuery,
                        directCanonicalRepo: directCanonicalRepo,
                        isDark: isDark,
                        accent: accent,
                        green: green,
                        isBusy: isBusy
                    )
                } else {
                    discoveryListContent(
                        recipe: recipe,
                        baseConfig: baseConfig,
                        trimmedQuery: trimmedQuery,
                        isDark: isDark,
                        accent: accent,
                        green: green,
                        isBusy: isBusy
                    )
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func directRepoCard(
        repoID: String,
        recipe: ComputeRecipe,
        isDark: Bool,
        accent: Color,
        isBusy: Bool
    ) -> some View {
        let isSelected = selectedCandidate?.matches(customRepoID: repoID) == true
        let displayName = viewModel.customModelEntry(repoID: repoID, recipe: recipe)?.displayName
            ?? ComputeCustomModelEntry.defaultDisplayName(for: repoID)

        return ComputeSelectableRow(
            isSelected: isSelected,
            isDark: isDark,
            cornerRadius: 9,
            minHeight: 46,
            leadingPadding: 10,
            trailingPadding: 10,
            verticalPadding: 8,
            selectedFill: accent.opacity(isDark ? 0.18 : 0.12),
            hoverFill: accent.opacity(isDark ? 0.11 : 0.07),
            borderColor: accent.opacity(isSelected ? 0.45 : 0.25),
            usePressStyle: true,
            accessibilityText: "\(l10n.computeModelBrowserDirectRepoBadge): \(repoID)"
        ) {
            guard !isBusy else { return }
            selectCustomCandidate(repoID: repoID, displayName: displayName, discoveryItem: nil, recipe: recipe)
        } label: {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    HimalayaIcon("arrow.up.right.circle.fill", size: 12.5)
                        .foregroundStyle(accent)
                        .accessibilityHidden(true)
                    Text(repoID)
                        .font(.system(size: 12.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(HimalayaColor.textPrimary(isDark))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 4)
                    microPill(l10n.computeModelBrowserDirectRepoBadge, tint: accent, isDark: isDark)
                }
                Text(l10n.computeModelBrowserDirectRepoHint)
                    .font(.system(size: 11))
                    .foregroundStyle(HimalayaColor.textSecondary(isDark))
                    .lineLimit(1)
            }
        }
        .disabled(isBusy)
    }

    @ViewBuilder
    private func myModelsListContent(
        recipe: ComputeRecipe,
        baseConfig: ComputeDraftConfig,
        trimmedQuery: String,
        directCanonicalRepo: String?,
        isDark: Bool,
        accent: Color,
        green: Color,
        isBusy: Bool
    ) -> some View {
        let sections = buildLocalSections(recipe: recipe, baseConfig: baseConfig, query: trimmedQuery)
        let hasAny = !sections.favorites.isEmpty || !sections.custom.isEmpty || !sections.builtIn.isEmpty

        if !sections.favorites.isEmpty {
            localSectionBlock(title: l10n.computePopModelSectionFavorites, rows: sections.favorites, recipe: recipe, isDark: isDark, accent: accent, green: green, isBusy: isBusy)
        }
        if !sections.custom.isEmpty {
            localSectionBlock(title: l10n.computePopModelSectionCustom, rows: sections.custom, recipe: recipe, isDark: isDark, accent: accent, green: green, isBusy: isBusy)
        }
        if !sections.builtIn.isEmpty {
            localSectionBlock(title: l10n.computePopModelSectionRecommended, rows: sections.builtIn, recipe: recipe, isDark: isDark, accent: accent, green: green, isBusy: isBusy)
        }

        if !hasAny && !trimmedQuery.isEmpty && directCanonicalRepo == nil {
            VStack(alignment: .leading, spacing: 10) {
                Text(l10n.computeModelBrowserEmptyTitle)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(HimalayaColor.textPrimary(isDark))
                Text(l10n.computeModelBrowserEmptyHint)
                    .font(.system(size: 12))
                    .foregroundStyle(HimalayaColor.textSecondary(isDark))
                    .fixedSize(horizontal: false, vertical: true)
                HimalayaSecondaryButton(
                    l10n.computeModelBrowserSearchHubAction(query: trimmedQuery),
                    systemImage: "magnifyingglass"
                ) {
                    selectCategory(.trending, recipe: recipe, query: trimmedQuery)
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(HimalayaColor.segmentedTrack(isDark).opacity(isDark ? 0.36 : 0.44), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
    }

    @ViewBuilder
    private func localSectionBlock(
        title: String,
        rows: [ComputeBrowserLocalRow],
        recipe: ComputeRecipe,
        isDark: Bool,
        accent: Color,
        green: Color,
        isBusy: Bool
    ) -> some View {
        let favHelp = l10n.computePopModelFavoriteHelp
        let unfavHelp = l10n.computePopModelUnfavoriteHelp
        let deleteHelp = l10n.computePopModelDeleteCustomHelp
        let tokenLabel = l10n.computePopRequiresTokenBadge
        let reasoningLabel = l10n.computeModelBrowserTagReasoning
        let runningLabel = l10n.computeModelBrowserRunningBadge
        let hotSwapMode = isHotSwap

        Section {
            ForEach(rows) { @Sendable row in
                ComputeSelectableRow(
                    isSelected: row.isSelectedCandidate,
                    isDark: isDark,
                    cornerRadius: 8,
                    minHeight: 40,
                    leadingPadding: 10,
                    trailingPadding: 6,
                    verticalPadding: 6,
                    selectedFill: accent.opacity(isDark ? 0.16 : 0.11),
                    borderColor: row.isSelectedCandidate ? accent.opacity(0.36) : nil,
                    usePressStyle: true,
                    accessibilityText: row.title
                ) {
                    guard !isBusy else { return }
                    HimalayaHaptics.tap()
                    confirmedUnknownVRAM = false
                    switch row.kind {
                    case .builtIn(let spec):
                        selectedCandidate = .builtIn(spec)
                    case .custom(let entry):
                        selectedCandidate = .custom(repoID: entry.repoID, displayName: entry.displayName, discoveryItem: nil)
                        viewModel.ensureCustomModelMetadataLoaded(repoID: entry.repoID, recipe: recipe)
                    }
                } label: {
                    HStack(spacing: 8) {
                        if row.isCurrentActive {
                            Circle()
                                .fill(hotSwapMode ? green : accent)
                                .frame(width: 6.5, height: 6.5)
                                .accessibilityHidden(true)
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 5) {
                                Text(row.title)
                                    .font(.system(size: 13, weight: (row.isSelectedCandidate || row.isCurrentActive) ? .semibold : .medium))
                                    .foregroundStyle(HimalayaColor.textPrimary(isDark))
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                if hotSwapMode && row.isCurrentActive {
                                    Self.microPill(runningLabel, tint: green, isDark: isDark)
                                }
                                if row.isReasoning && recipe == .llm {
                                    Self.microPill(reasoningLabel, tint: accent, isDark: isDark)
                                }
                                if row.isGated {
                                    Self.microPill(tokenLabel, tint: HimalayaColor.statusAmber(isDark), isDark: isDark)
                                }
                            }
                            if let sub = row.subtitle, !sub.isEmpty {
                                Text(sub)
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(HimalayaColor.textTertiary(isDark))
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                        }
                        Spacer(minLength: 4)
                    }
                } trailing: {
                    ComputeRowMiniIconButton(
                        systemImage: row.isFavorite ? "star.fill" : "star",
                        helpText: row.isFavorite ? unfavHelp : favHelp,
                        tint: row.isFavorite ? HimalayaColor.statusAmber(isDark) : HimalayaColor.textTertiary(isDark),
                        isDark: isDark
                    ) {
                        HimalayaHaptics.tap()
                        switch row.kind {
                        case .builtIn(let spec): viewModel.toggleFavoriteBuiltInModel(spec.id)
                        case .custom(let entry): viewModel.toggleFavoriteCustomModel(repoID: entry.repoID, displayName: entry.displayName, recipe: entry.recipe)
                        }
                    }
                    if case .custom(let entry) = row.kind {
                        ComputeRowMiniIconButton(
                            systemImage: "trash",
                            helpText: deleteHelp,
                            tint: HimalayaColor.textTertiary(isDark),
                            isDark: isDark
                        ) {
                            HimalayaHaptics.tap()
                            let wasSelectedDeleted = selectedCandidate?.matches(customRepoID: entry.repoID) == true
                            viewModel.removeCustomModel(repoID: entry.repoID, recipe: entry.recipe)
                            if wasSelectedDeleted {
                                let freshBaseConfig = hotSwapMode ? viewModel.effectiveExecutionConfig : viewModel.draftConfig
                                selectedCandidate = initialCandidate(for: freshBaseConfig)
                                confirmedUnknownVRAM = false
                            }
                        }
                    }
                }
                .disabled(isBusy)
            }
        } header: {
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(HimalayaColor.textTertiary(isDark))
                .padding(.horizontal, 6)
                .padding(.top, 4)
        }
    }

    @ViewBuilder
    private func discoveryListContent(
        recipe: ComputeRecipe,
        baseConfig: ComputeDraftConfig,
        trimmedQuery: String,
        isDark: Bool,
        accent: Color,
        green: Color,
        isBusy: Bool
    ) -> some View {
        let items = viewModel.modelBrowserItems
        let activeCustomKey = baseConfig.customModelRepoID.flatMap { CanonicalHFRepoID.cacheKey($0) }
        let activeBuiltInRepoKey: String? = (baseConfig.customModelRepoID == nil)
            ? ComputeModelCatalog.model(id: baseConfig.modelID)?.hfRepoID.flatMap { CanonicalHFRepoID.cacheKey($0) }
            : nil

        if viewModel.isLoadingModelBrowser && items.isEmpty {
            HStack(spacing: 8) {
                LeadingIndicatorSlot(
                    idleContent: .none,
                    isLoading: true,
                    isConfirmed: false,
                    checkmarkColor: green,
                    spinnerTint: accent
                )
                Text(l10n.computeModelBrowserLoading)
                    .font(.system(size: 12.5))
                    .foregroundStyle(HimalayaColor.textSecondary(isDark))
            }
            .frame(maxWidth: .infinity, alignment: .center)
            .padding(.vertical, 48)
        } else if let errorMsg = viewModel.modelBrowserError, items.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    HimalayaIcon("wifi.exclamationmark", size: 15)
                        .foregroundStyle(HimalayaColor.statusAmber(isDark))
                        .accessibilityHidden(true)
                    Text(errorMsg)
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(HimalayaColor.textPrimary(isDark))
                        .fixedSize(horizontal: false, vertical: true)
                }
                Text(l10n.computeModelBrowserOfflineFallbackHint)
                    .font(.system(size: 11.5))
                    .foregroundStyle(HimalayaColor.textSecondary(isDark))
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    HimalayaSecondaryButton(l10n.retryAction, systemImage: "arrow.clockwise") {
                        viewModel.loadModelBrowserCatalog(
                            recipe: recipe,
                            category: selectedCategory,
                            sort: selectedSort,
                            query: trimmedQuery,
                            debounceMs: 0,
                            forceRefresh: true
                        )
                    }
                    HimalayaSecondaryButton(l10n.computeModelBrowserSwitchToMyModelsAction, systemImage: "star") {
                        selectCategory(.myModels, recipe: recipe, query: trimmedQuery)
                    }
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(HimalayaColor.statusAmber(isDark).opacity(isDark ? 0.10 : 0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(HimalayaColor.statusAmber(isDark).opacity(0.24), lineWidth: 1)
                    .allowsHitTesting(false)
            )
        } else if items.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                Text(l10n.computeModelBrowserEmptyTitle)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(HimalayaColor.textPrimary(isDark))
                Text(l10n.computeModelBrowserEmptyHint)
                    .font(.system(size: 12))
                    .foregroundStyle(HimalayaColor.textSecondary(isDark))
                    .fixedSize(horizontal: false, vertical: true)
                HimalayaSecondaryButton(
                    recipe == .llm ? l10n.computePopModelSearchOnHF : l10n.computePopModelSearchOnHFGeneral,
                    systemImage: "arrow.up.right.square"
                ) {
                    openHFSearchInBrowser(query: trimmedQuery, recipe: recipe)
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(HimalayaColor.segmentedTrack(isDark).opacity(isDark ? 0.36 : 0.44), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        } else {
            let favHelp = l10n.computePopModelSaveFavoriteHelp
            let unfavHelp = l10n.computePopModelUnfavoriteHelp
            let tokenLabel = l10n.computePopRequiresTokenBadge
            let visionLabel = l10n.computeModelBrowserTagVision
            let reasoningLabel = l10n.computeModelBrowserTagReasoning
            let runningLabel = l10n.computeModelBrowserRunningBadge
            let currentCandidate = selectedCandidate
            let hotSwapMode = isHotSwap
            let frozenFavorites = frozenFavoriteKeys(for: items, recipe: recipe)

            ForEach(items) { @Sendable item in
                let itemKey = CanonicalHFRepoID.cacheKey(item.repoID) ?? item.repoID.lowercased()
                let isSelected = currentCandidate?.matches(customRepoID: item.repoID) == true
                let isCurrent = (activeCustomKey == itemKey) || (activeBuiltInRepoKey == itemKey)
                let isFav = frozenFavorites.contains(itemKey)
                let dlText = Self.formatCompactCount(item.downloads)
                let likesText = Self.formatCompactCount(item.likes)

                ComputeSelectableRow(
                    isSelected: isSelected,
                    isDark: isDark,
                    cornerRadius: 8,
                    minHeight: 46,
                    leadingPadding: 10,
                    trailingPadding: 6,
                    verticalPadding: 7,
                    selectedFill: accent.opacity(isDark ? 0.16 : 0.11),
                    borderColor: isSelected ? accent.opacity(0.36) : nil,
                    usePressStyle: true,
                    accessibilityText: "\(item.repoID), \(dlText)"
                ) {
                    guard !isBusy else { return }
                    let displayName = viewModel.customModelEntry(repoID: item.repoID, recipe: recipe)?.displayName ?? item.modelName
                    selectCustomCandidate(repoID: item.repoID, displayName: displayName, discoveryItem: item, recipe: recipe)
                } label: {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 5) {
                            if isCurrent {
                                Circle()
                                    .fill(hotSwapMode ? green : accent)
                                    .frame(width: 6.5, height: 6.5)
                                    .accessibilityHidden(true)
                            }
                            Text(item.modelName)
                                .font(.system(size: 13, weight: (isSelected || isCurrent) ? .semibold : .medium))
                                .foregroundStyle(HimalayaColor.textPrimary(isDark))
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer(minLength: 4)
                            if hotSwapMode && isCurrent {
                                Self.microPill(runningLabel, tint: green, isDark: isDark)
                            }
                            if item.isVision {
                                Self.microPill(visionLabel, tint: accent, isDark: isDark)
                            } else if item.isReasoning && recipe == .llm {
                                Self.microPill(reasoningLabel, tint: accent, isDark: isDark)
                            }
                            if item.isGated {
                                Self.microPill(tokenLabel, tint: HimalayaColor.statusAmber(isDark), isDark: isDark)
                            }
                        }

                        HStack(spacing: 8) {
                            Text(item.author ?? item.repoID)
                                .font(.system(size: 11))
                                .foregroundStyle(HimalayaColor.textTertiary(isDark))
                                .lineLimit(1)
                                .truncationMode(.tail)

                            if let ctxText = Self.formatContextTokens(item.contextLength) {
                                Text(ctxText)
                                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                                    .foregroundStyle(HimalayaColor.textSecondary(isDark))
                                    .lineLimit(1)
                            }

                            Spacer(minLength: 4)

                            HStack(spacing: 8) {
                                HStack(spacing: 2) {
                                    HimalayaIcon("arrow.down.circle", size: 10)
                                        .accessibilityHidden(true)
                                    Text(dlText)
                                }
                                HStack(spacing: 2) {
                                    HimalayaIcon("heart", size: 9.5)
                                        .accessibilityHidden(true)
                                    Text(likesText)
                                }
                            }
                            .font(.system(size: 11))
                            .monospacedDigit()
                            .foregroundStyle(HimalayaColor.textTertiary(isDark))
                            .fixedSize()
                        }
                    }
                } trailing: {
                    ComputeRowMiniIconButton(
                        systemImage: isFav ? "star.fill" : "star",
                        helpText: isFav ? unfavHelp : favHelp,
                        tint: isFav ? HimalayaColor.statusAmber(isDark) : HimalayaColor.textTertiary(isDark),
                        isDark: isDark
                    ) {
                        HimalayaHaptics.tap()
                        viewModel.toggleFavoriteCustomModel(repoID: item.repoID, displayName: item.modelName, recipe: recipe)
                    }
                }
                .disabled(isBusy)
            }
        }
    }

    // MARK: - Right Pane: Live Detail & Real-Time Authoritative VRAM Inspector

    private func detailInspectorPane(
        recipe: ComputeRecipe,
        baseConfig: ComputeDraftConfig,
        effectiveQuant: QuantizationPreset,
        effectiveContext: ComputeContextLengthOption,
        hotSwapVerdict: ComputeModelSwapVRAMVerdict?,
        rawHotSwapVerdict: ComputeModelSwapVRAMVerdict?,
        draftEval: (spec: ComputeModelSpec?, estimate: ComputeVRAMEstimate, missingHFToken: Bool)?,
        vramCapacityGB: Double,
        isDark: Bool,
        accent: Color,
        green: Color,
        isBusy: Bool
    ) -> some View {
        HimalayaScrollView(.vertical, indicators: .overlay) {
            if let candidate = selectedCandidate {
                let repoID = candidate.repoID
                let isFetchingMeta = repoID.map { viewModel.isFetchingModelMetadata(for: $0) } ?? false
                let isFav: Bool = switch candidate {
                case .builtIn(let spec): viewModel.isFavoriteBuiltInModel(spec.id)
                case .custom(let repo, _, _): viewModel.isFavoriteCustomModel(repoID: repo, recipe: recipe)
                }

                VStack(alignment: .leading, spacing: 12) {
                    // 1. Model Identity Header
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(alignment: .top, spacing: 6) {
                            Text(candidate.displayName)
                                .font(.system(size: 14.5, weight: .semibold))
                                .foregroundStyle(HimalayaColor.textPrimary(isDark))
                                .lineLimit(2)
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 4)
                            ComputeRowMiniIconButton(
                                systemImage: isFav ? "star.fill" : "star",
                                helpText: isFav ? l10n.computePopModelUnfavoriteHelp : l10n.computePopModelFavoriteHelp,
                                tint: isFav ? HimalayaColor.statusAmber(isDark) : HimalayaColor.textTertiary(isDark),
                                isDark: isDark
                            ) {
                                HimalayaHaptics.tap()
                                switch candidate {
                                case .builtIn(let spec): viewModel.toggleFavoriteBuiltInModel(spec.id)
                                case .custom(let repo, let name, _): viewModel.toggleFavoriteCustomModel(repoID: repo, displayName: name, recipe: recipe)
                                }
                            }
                        }

                        if let repoID, !repoID.isEmpty {
                            HStack(spacing: 4) {
                                Text(repoID)
                                    .font(.system(size: 11.5, design: .monospaced))
                                    .foregroundStyle(HimalayaColor.textSecondary(isDark))
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Spacer(minLength: 2)
                                ComputeRowMiniIconButton(
                                    systemImage: isRepoCopied ? "checkmark" : "doc.on.doc",
                                    helpText: l10n.computeModelBrowserCopyRepoHelp,
                                    tint: isRepoCopied ? green : HimalayaColor.textTertiary(isDark),
                                    isDark: isDark
                                ) {
                                    copyRepoID(repoID)
                                }
                                ComputeRowMiniIconButton(
                                    systemImage: "arrow.up.right.square",
                                    helpText: l10n.computeModelBrowserOpenHFHelp,
                                    tint: HimalayaColor.textTertiary(isDark),
                                    isDark: isDark
                                ) {
                                    if let url = URL(string: "https://huggingface.co/\(repoID)") {
                                        NSWorkspace.shared.open(url)
                                    }
                                }
                            }
                        }

                        candidateMetadataTags(
                            candidate: candidate,
                            resolvedSpec: isHotSwap ? resolvedHotSwapSpec(candidate: candidate, recipe: recipe) : draftEval?.spec,
                            recipe: recipe,
                            isDark: isDark,
                            accent: accent
                        )
                    }

                    // 2. Quantization & Context Length selectors (LLM only)
                    if recipe == .llm {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(l10n.computeModelBrowserQuantizationTitle)
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(HimalayaColor.textTertiary(isDark))
                            ComputeQuantizationSegmentedControl(
                                selection: $selectedQuantization,
                                l10n: l10n,
                                isDisabled: isBusy
                            )
                        }
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 4) {
                                Text(l10n.computeContextLengthLabel)
                                    .font(.system(size: 11.5, weight: .semibold))
                                    .foregroundStyle(HimalayaColor.textTertiary(isDark))
                                HimalayaHelpPopoverTrigger(
                                    accessibilityLabel: l10n.computeContextLengthLabel,
                                    helpText: l10n.computeContextLengthLabel,
                                    arrowEdge: .trailing
                                ) {
                                    Text(l10n.computeContextLengthHelp)
                                        .font(.system(size: 12))
                                        .foregroundStyle(HimalayaColor.textSecondary(isDark))
                                        .fixedSize(horizontal: false, vertical: true)
                                        .frame(width: 248, alignment: .leading)
                                        .padding(12)
                                }
                                Spacer(minLength: 0)
                            }
                            ComputeContextLengthSegmentedControl(
                                selection: $selectedContextLength,
                                l10n: l10n,
                                isDisabled: isBusy,
                                compact: true
                            )
                        }
                    }

                    // 3. Authoritative Real-Time VRAM Evaluation Card
                    vramAssessmentCard(
                        recipe: recipe,
                        baseConfig: baseConfig,
                        candidate: candidate,
                        effectiveQuant: effectiveQuant,
                        effectiveContext: effectiveContext,
                        hotSwapVerdict: hotSwapVerdict,
                        rawHotSwapVerdict: rawHotSwapVerdict,
                        draftEval: draftEval,
                        vramCapacityGB: vramCapacityGB,
                        isFetchingMeta: isFetchingMeta,
                        isDark: isDark,
                        accent: accent,
                        green: green,
                        isBusy: isBusy
                    )

                    // 4. Hot-Swap Automatic Rollback Guarantee
                    if isHotSwap {
                        HStack(alignment: .top, spacing: 7) {
                            HimalayaIcon("shield.checkered", size: 12)
                                .foregroundStyle(green)
                                .padding(.top, 1)
                                .accessibilityHidden(true)
                            Text(l10n.computeModelBrowserHotSwapRollbackNote)
                                .font(.system(size: 11.5))
                                .foregroundStyle(HimalayaColor.textSecondary(isDark))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(green.opacity(isDark ? 0.10 : 0.07), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .strokeBorder(green.opacity(0.22), lineWidth: 1)
                                .allowsHitTesting(false)
                        )
                    }
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                VStack(spacing: 8) {
                    HimalayaIcon("cube.transparent", size: 22)
                        .foregroundStyle(HimalayaColor.textTertiary(isDark))
                        .accessibilityHidden(true)
                    Text(l10n.computeModelBrowserSelectPrompt)
                        .font(.system(size: 12))
                        .foregroundStyle(HimalayaColor.textSecondary(isDark))
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(24)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    @ViewBuilder
    private func candidateMetadataTags(
        candidate: ComputeBrowserCandidate,
        resolvedSpec: ComputeModelSpec?,
        recipe: ComputeRecipe,
        isDark: Bool,
        accent: Color
    ) -> some View {
        let item = candidate.discoveryItem
        let isVision = item?.isVision ?? false
        let isReasoning: Bool = if let item {
            item.isReasoning
        } else if let repo = candidate.repoID {
            CodingAgentEndpointDescriptor.detectsReasoningSupport(modelID: repo, customModelRepoID: repo)
        } else {
            false
        }
        let isGated = (resolvedSpec?.requiresHFToken ?? false) || candidate.knownGated
        let contextTokens = resolvedSpec?.maxContextTokens ?? item?.contextLength
        let arch = item?.architecture
        let hasAnyTag = isVision || (isReasoning && recipe == .llm) || isGated || arch != nil || contextTokens != nil || (item != nil)

        if hasAnyTag {
            SentenceFlowLayout(horizontalSpacing: 5, lineSpacing: 5) {
                if isVision {
                    microPill(l10n.computeModelBrowserTagVision, tint: accent, isDark: isDark)
                }
                if isReasoning && recipe == .llm {
                    microPill(l10n.computeModelBrowserTagReasoning, tint: accent, isDark: isDark)
                }
                if let arch, !arch.isEmpty {
                    microPill(arch, tint: HimalayaColor.textSecondary(isDark), isDark: isDark)
                }
                if let ctxText = Self.formatContextTokens(contextTokens) {
                    microPill(ctxText, tint: HimalayaColor.textSecondary(isDark), isDark: isDark)
                }
                if isGated {
                    microPill(l10n.computePopRequiresTokenBadge, tint: HimalayaColor.statusAmber(isDark), isDark: isDark)
                }
                if let item {
                    microPill("↓ \(Self.formatCompactCount(item.downloads)) · ♡ \(Self.formatCompactCount(item.likes))", tint: HimalayaColor.textSecondary(isDark), isDark: isDark)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func vramAssessmentCard(
        recipe: ComputeRecipe,
        baseConfig: ComputeDraftConfig,
        candidate: ComputeBrowserCandidate,
        effectiveQuant: QuantizationPreset,
        effectiveContext: ComputeContextLengthOption,
        hotSwapVerdict: ComputeModelSwapVRAMVerdict?,
        rawHotSwapVerdict: ComputeModelSwapVRAMVerdict?,
        draftEval: (spec: ComputeModelSpec?, estimate: ComputeVRAMEstimate, missingHFToken: Bool)?,
        vramCapacityGB: Double,
        isFetchingMeta: Bool,
        isDark: Bool,
        accent: Color,
        green: Color,
        isBusy: Bool
    ) -> some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        let estimate: ComputeVRAMEstimate? = isHotSwap ? hotSwapVerdict?.estimate : draftEval?.estimate
        let isSameAsCurrentHotSwap: Bool = isHotSwap && (hotSwapVerdict == nil || hotSwapVerdict == .sameAsCurrent)
        let missingHFToken: Bool = if isHotSwap {
            if case .missingHFToken = hotSwapVerdict { true } else { false }
        } else {
            draftEval?.missingHFToken ?? false
        }
        let isHotSwapUnknown: Bool = if case .requiresUnknownVRAMConfirmation = rawHotSwapVerdict { true } else { false }

        let statusInfo = resolveVRAMStatusInfo(
            estimate: estimate,
            isSameAsCurrentHotSwap: isSameAsCurrentHotSwap,
            isFetchingMeta: isFetchingMeta,
            isDark: isDark,
            green: green
        )

        return VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 6) {
                Text(l10n.computeModelBrowserVRAMSectionTitle)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(HimalayaColor.textTertiary(isDark))
                Spacer(minLength: 4)
                if isFetchingMeta && (estimate?.isUnknown ?? true) {
                    LeadingIndicatorSlot(
                        idleContent: .none,
                        isLoading: true,
                        isConfirmed: false,
                        checkmarkColor: green,
                        spinnerTint: accent
                    )
                } else {
                    microPill(statusInfo.label, tint: statusInfo.tint, isDark: isDark)
                }
            }

            if let breakdown = estimate?.breakdown {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(String(format: "%.1f / %.0f GB", breakdown.requiredGB, breakdown.capacityGB))
                        .font(.system(size: 16, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(statusInfo.tint)
                    Spacer(minLength: 4)
                    if recipe == .llm {
                        Text(breakdown.selectedQuantization.rawValue)
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                            .foregroundStyle(HimalayaColor.textSecondary(isDark))
                    }
                }

                ComputeProgressTrack(
                    fraction: breakdown.capacityGB > 0 ? min(1.0, breakdown.requiredGB / breakdown.capacityGB) : 1.0,
                    fillColor: statusInfo.tint,
                    isDark: isDark,
                    height: 5,
                    reduceMotion: reduceMotion
                )

                Text(l10n.computeModelBrowserVRAMBreakdown(
                    weights: String(format: "%.1f", breakdown.weightsGB),
                    kv: String(format: "%.1f", breakdown.kvCacheGB),
                    overhead: String(format: "%.1f", breakdown.systemOverheadGB)
                ))
                .font(.system(size: 11))
                .monospacedDigit()
                .foregroundStyle(HimalayaColor.textTertiary(isDark))
                .fixedSize(horizontal: false, vertical: true)

                if !breakdown.fits {
                    if isHotSwap {
                        Text(l10n.computeHotSwapBlockedOverflowReason(
                            requiredGB: String(format: "%.1f", breakdown.requiredGB),
                            capacityGB: String(format: "%.0f", breakdown.capacityGB)
                        ))
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(HimalayaColor.statusRed(isDark))
                        .fixedSize(horizontal: false, vertical: true)
                    } else {
                        Text(l10n.computeModelBrowserVRAMOverflowDraftHint(
                            required: String(format: "%.1f", breakdown.requiredGB),
                            capacity: String(format: "%.0f", breakdown.capacityGB)
                        ))
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(HimalayaColor.statusRed(isDark))
                        .fixedSize(horizontal: false, vertical: true)

                        draftOverflowQuickFixes(
                            recipe: recipe,
                            baseConfig: baseConfig,
                            breakdown: breakdown,
                            spec: draftEval?.spec,
                            effectiveQuant: effectiveQuant,
                            effectiveContext: effectiveContext
                        )
                    }
                } else if breakdown.capacityGB > 0 && breakdown.requiredGB >= breakdown.capacityGB * ComputeModelSwapPlanner.tightUsageThresholdRatio {
                    Text(l10n.computeHotSwapTightHint)
                        .font(.system(size: 11.5))
                        .foregroundStyle(HimalayaColor.statusAmber(isDark))
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else if case .incompatibleFormat = estimate {
                Text(l10n.computeHotSwapBlockedIncompatibleFormatReason)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(HimalayaColor.statusRed(isDark))
                    .fixedSize(horizontal: false, vertical: true)
            } else if isFetchingMeta {
                HStack(spacing: 6) {
                    LeadingIndicatorSlot(idleContent: .none, isLoading: true, isConfirmed: false, checkmarkColor: green, spinnerTint: accent)
                    Text(l10n.computeModelBrowserVRAMLoading)
                        .font(.system(size: 11.5))
                        .foregroundStyle(HimalayaColor.textSecondary(isDark))
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else if isSameAsCurrentHotSwap {
                // Evaluate current active config breakdown so current model still shows exact live VRAM!
                let liveEst = viewModel.currentVRAMEstimate
                if let b = liveEst.breakdown {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(String(format: "%.1f / %.0f GB", b.requiredGB, b.capacityGB))
                            .font(.system(size: 16, weight: .semibold, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(green)
                        Spacer(minLength: 4)
                        if recipe == .llm {
                            Text(b.selectedQuantization.rawValue)
                                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                .foregroundStyle(HimalayaColor.textSecondary(isDark))
                        }
                    }
                    ComputeProgressTrack(
                        fraction: b.capacityGB > 0 ? min(1.0, b.requiredGB / b.capacityGB) : 1.0,
                        fillColor: green,
                        isDark: isDark,
                        height: 5,
                        reduceMotion: reduceMotion
                    )
                }
                Text(l10n.computeHotSwapSelectHint)
                    .font(.system(size: 11.5))
                    .foregroundStyle(HimalayaColor.textTertiary(isDark))
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text(l10n.computeVRAMUnknownLegend)
                    .font(.system(size: 11.5))
                    .foregroundStyle(HimalayaColor.textSecondary(isDark))
                    .fixedSize(horizontal: false, vertical: true)

                if isHotSwap && isHotSwapUnknown {
                    HStack(spacing: 8) {
                        Toggle(l10n.computeHotSwapConfirmUnknownToggle, isOn: $confirmedUnknownVRAM)
                            .labelsHidden()
                            .toggleStyle(HimalayaSwitchToggleStyle())
                            .disabled(isBusy)
                        Text(l10n.computeHotSwapConfirmUnknownToggle)
                            .font(.system(size: 11.5))
                            .foregroundStyle(HimalayaColor.textPrimary(isDark))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.top, 2)
                }
            }

            if missingHFToken {
                VStack(alignment: .leading, spacing: 6) {
                    Text(l10n.computeModelBrowserGatedTokenHint)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(HimalayaColor.statusAmber(isDark))
                        .fixedSize(horizontal: false, vertical: true)
                    HimalayaSecondaryButton(l10n.computeHotSwapConfigureTokenLink, systemImage: "key.fill") {
                        viewModel.presentSheet(.secretEditor(.huggingFace))
                    }
                }
                .padding(.top, 2)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(HimalayaColor.segmentedTrack(isDark).opacity(isDark ? 0.44 : 0.40), in: shape)
        .overlay(shape.strokeBorder(HimalayaColor.borderSubtle(isDark), lineWidth: 1).allowsHitTesting(false))
    }

    nonisolated static func recommendedLowerQuantForDraftOverflow(
        recipe: ComputeRecipe,
        baseConfig: ComputeDraftConfig,
        spec: ComputeModelSpec?,
        effectiveQuant: QuantizationPreset,
        effectiveContext: ComputeContextLengthOption
    ) -> QuantizationPreset? {
        guard recipe == .llm, let spec, effectiveQuant != .q4_K_M else { return nil }
        var testCfg = baseConfig
        testCfg.recipe = recipe
        testCfg.quantization = .q4_K_M
        if effectiveContext != testCfg.contextLength || effectiveContext != testCfg.effectiveContextLengthPreset {
            testCfg.extraLlamaArgs = ColabLlamaArgsSanitizer.removingContextSizeFlags(from: testCfg.extraLlamaArgs)
        }
        testCfg.contextLength = effectiveContext
        if case .estimated(let q4) = ComputeVRAMEstimator.estimate(config: testCfg, model: spec), q4.fits {
            return .q4_K_M
        }
        return nil
    }

    @ViewBuilder
    private func draftOverflowQuickFixes(
        recipe: ComputeRecipe,
        baseConfig: ComputeDraftConfig,
        breakdown: ComputeVRAMBreakdown,
        spec: ComputeModelSpec?,
        effectiveQuant: QuantizationPreset,
        effectiveContext: ComputeContextLengthOption
    ) -> some View {
        let lowerQuant = Self.recommendedLowerQuantForDraftOverflow(
            recipe: recipe,
            baseConfig: baseConfig,
            spec: spec,
            effectiveQuant: effectiveQuant,
            effectiveContext: effectiveContext
        )
        let upgradeGPU = ComputeLaunchGateEvaluator.recommendedUpgradeAccelerator(
            for: breakdown.requiredGB,
            current: baseConfig.accelerator,
            require80GB: baseConfig.effectiveRequire80GB
        )

        if lowerQuant != nil || upgradeGPU != nil {
            SentenceFlowLayout(horizontalSpacing: 6, lineSpacing: 6) {
                if let q = lowerQuant {
                    HimalayaSecondaryButton(l10n.computeFixSwitchQuant(q.rawValue)) {
                        selectedQuantization = q
                    }
                }
                if let gpu = upgradeGPU {
                    let title = gpu == .a100 ? l10n.computeFixUpgradeA100 : (gpu == .g4 ? l10n.computeFixUpgradeG4 : l10n.computeFixUpgradeGPU(gpu.cliFlagValue))
                    HimalayaSecondaryButton(title) {
                        viewModel.selectAccelerator(gpu)
                        if gpu == .a100 { viewModel.setRequire80GB(true) }
                    }
                }
            }
            .padding(.top, 2)
        }
    }

    // MARK: - Footer Leading Content

    @ViewBuilder
    private func footerLeadingContent(
        baseConfig: ComputeDraftConfig,
        targetGPU: ColabAccelerator,
        roundedVRAMGB: Int,
        isDark: Bool,
        green: Color,
        isBusy: Bool
    ) -> some View {
        HStack(spacing: 8) {
            if isHotSwap {
                ComputeStatusPill(
                    text: l10n.computeHotSwapPreservedGPUBadge(gpu: targetGPU.cliFlagValue, vramGB: roundedVRAMGB),
                    tint: green,
                    isDark: isDark
                )
                let currentName = resolvedCurrentModelName(config: baseConfig)
                let currentTarget = ComputeModelSwapTarget.fromConfig(baseConfig, displayName: currentName)
                let reloadVerdict = viewModel.evaluateModelSwap(currentTarget, confirmedUnknownVRAM: true, allowReloadCurrent: true)
                if baseConfig.recipe.supportsModelHotSwap && reloadVerdict.isAllowed {
                    HimalayaSecondaryButton(l10n.computeHotSwapReloadCurrentButton, systemImage: "arrow.clockwise", isDisabled: isBusy) {
                        _ = viewModel.startModelHotSwap(target: currentTarget, confirmedUnknownVRAM: true, allowReloadCurrent: true)
                    }
                }
            } else {
                ComputeStatusPill(
                    text: "\(targetGPU.cliFlagValue) · \(roundedVRAMGB) GB",
                    tint: HimalayaColor.textSecondary(isDark),
                    isDark: isDark
                )
            }
        }
    }

    // MARK: - Actions & Helpers

    private func selectCategory(_ category: HFModelCatalogCategory, recipe: ComputeRecipe, query: String) {
        HimalayaHaptics.tap()
        selectedCategory = category
        if category.isLocalOnly {
            viewModel.loadModelBrowserCatalog(recipe: recipe, category: category, sort: selectedSort, query: "", debounceMs: 0)
        } else {
            viewModel.loadModelBrowserCatalog(recipe: recipe, category: category, sort: selectedSort, query: query, debounceMs: 0)
        }
    }

    private func handleSearchSubmit(recipe: ComputeRecipe, trimmedQuery: String, directCanonicalRepo: String?) {
        if let repo = directCanonicalRepo {
            let name = viewModel.customModelEntry(repoID: repo, recipe: recipe)?.displayName ?? ComputeCustomModelEntry.defaultDisplayName(for: repo)
            selectCustomCandidate(repoID: repo, displayName: name, discoveryItem: nil, recipe: recipe)
        } else if selectedCategory.isLocalOnly && trimmedQuery.count >= 2 {
            selectCategory(.trending, recipe: recipe, query: trimmedQuery)
        } else if !selectedCategory.isLocalOnly {
            viewModel.loadModelBrowserCatalog(recipe: recipe, category: selectedCategory, sort: selectedSort, query: trimmedQuery, debounceMs: 0)
        }
    }

    private func selectCustomCandidate(repoID: String, displayName: String, discoveryItem: ComputeHFModelSearchItem?, recipe: ComputeRecipe) {
        HimalayaHaptics.tap()
        confirmedUnknownVRAM = false
        selectedCandidate = .custom(repoID: repoID, displayName: displayName, discoveryItem: discoveryItem)
        viewModel.ensureCustomModelMetadataLoaded(repoID: repoID, recipe: recipe)
    }

    nonisolated static func shouldCommitDraftContextLength(
        baseConfig: ComputeDraftConfig,
        effectiveContext: ComputeContextLengthOption
    ) -> Bool {
        effectiveContext != baseConfig.contextLength || effectiveContext != baseConfig.effectiveContextLengthPreset
    }

    private func commitSelection(
        baseConfig: ComputeDraftConfig,
        effectiveQuant: QuantizationPreset,
        effectiveContext: ComputeContextLengthOption,
        pendingSwapTarget: ComputeModelSwapTarget?,
        pendingKnownGated: Bool
    ) {
        if isHotSwap {
            guard let target = pendingSwapTarget else { return }
            let started = viewModel.startModelHotSwap(
                target: target,
                confirmedUnknownVRAM: confirmedUnknownVRAM,
                knownGated: pendingKnownGated
            )
            if started, let customRepo = target.customModelRepoID,
               viewModel.customModelEntry(repoID: customRepo, recipe: target.recipe) == nil {
                _ = viewModel.addCustomModel(repoID: customRepo, displayName: target.displayName, recipe: target.recipe, selectImmediately: false)
            }
        } else {
            guard let candidate = selectedCandidate else { return }
            switch candidate {
            case .builtIn(let spec):
                viewModel.selectBuiltInModel(spec)
            case .custom(let repoID, let displayName, _):
                if viewModel.customModelEntry(repoID: repoID, recipe: baseConfig.recipe) != nil {
                    viewModel.selectCustomModelRepo(repoID)
                } else {
                    _ = viewModel.addCustomModel(repoID: repoID, displayName: displayName, recipe: baseConfig.recipe, selectImmediately: true)
                }
            }
            if baseConfig.recipe == .llm {
                viewModel.selectQuantization(effectiveQuant)
                if Self.shouldCommitDraftContextLength(baseConfig: baseConfig, effectiveContext: effectiveContext) {
                    viewModel.selectContextLength(effectiveContext)
                }
            }
            HimalayaHaptics.success()
            viewModel.dismissActiveSheet()
        }
    }

    private func initialCandidate(for config: ComputeDraftConfig) -> ComputeBrowserCandidate? {
        if let customRepo = config.customModelRepoID?.trimmingCharacters(in: .whitespacesAndNewlines), !customRepo.isEmpty {
            let canonical = CanonicalHFRepoID.normalize(customRepo) ?? customRepo
            let name = viewModel.customModelEntry(repoID: canonical, recipe: config.recipe)?.displayName
                ?? ComputeCustomModelEntry.defaultDisplayName(for: canonical)
            return .custom(repoID: canonical, displayName: name, discoveryItem: nil)
        }
        if let builtIn = ComputeModelCatalog.model(id: config.modelID) {
            return .builtIn(builtIn)
        }
        return ComputeModelCatalog.models(for: config.recipe).first.map { .builtIn($0) }
    }

    private func resolvedSwapTarget(
        baseConfig: ComputeDraftConfig,
        effectiveQuant: QuantizationPreset,
        effectiveContext: ComputeContextLengthOption
    ) -> ComputeModelSwapTarget? {
        guard isHotSwap, let candidate = selectedCandidate else { return nil }
        let target: ComputeModelSwapTarget = switch candidate {
        case .builtIn(let spec):
            ComputeModelSwapTarget(recipe: baseConfig.recipe, modelID: spec.id, customModelRepoID: nil, quantization: effectiveQuant, contextLength: effectiveContext, displayName: spec.displayName)
        case .custom(let repoID, let displayName, _):
            ComputeModelSwapTarget(recipe: baseConfig.recipe, modelID: baseConfig.modelID, customModelRepoID: repoID, quantization: effectiveQuant, contextLength: effectiveContext, displayName: displayName)
        }
        return target.matches(baseConfig) ? nil : target
    }

    private func resolvedHotSwapSpec(candidate: ComputeBrowserCandidate, recipe: ComputeRecipe) -> ComputeModelSpec? {
        switch candidate {
        case .builtIn(let spec):
            return spec
        case .custom(let repoID, let name, _):
            let target = ComputeModelSwapTarget(recipe: recipe, modelID: viewModel.effectiveExecutionConfig.modelID, customModelRepoID: repoID, quantization: selectedQuantization, contextLength: selectedContextLength, displayName: name)
            return viewModel.modelSpec(for: target)
        }
    }

    private func evaluateDraftCandidate(
        baseConfig: ComputeDraftConfig,
        effectiveQuant: QuantizationPreset,
        effectiveContext: ComputeContextLengthOption
    ) -> (spec: ComputeModelSpec?, estimate: ComputeVRAMEstimate, missingHFToken: Bool)? {
        guard let candidate = selectedCandidate else { return nil }
        switch candidate {
        case .builtIn(let spec):
            return viewModel.evaluateDraftModelCandidate(
                recipe: baseConfig.recipe,
                modelID: spec.id,
                customRepoID: nil,
                quantization: effectiveQuant,
                contextLength: effectiveContext,
                knownGated: spec.requiresHFToken
            )
        case .custom(let repoID, _, let item):
            return viewModel.evaluateDraftModelCandidate(
                recipe: baseConfig.recipe,
                modelID: baseConfig.modelID,
                customRepoID: repoID,
                quantization: effectiveQuant,
                contextLength: effectiveContext,
                knownGated: item?.isGated ?? false
            )
        }
    }

    private func buildLocalSections(
        recipe: ComputeRecipe,
        baseConfig: ComputeDraftConfig,
        query: String
    ) -> (favorites: [ComputeBrowserLocalRow], custom: [ComputeBrowserLocalRow], builtIn: [ComputeBrowserLocalRow]) {
        var favorites: [ComputeBrowserLocalRow] = []
        var custom: [ComputeBrowserLocalRow] = []
        var builtIn: [ComputeBrowserLocalRow] = []
        let activeCustomRepo = baseConfig.customModelRepoID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasActiveCustom = activeCustomRepo.map { !$0.isEmpty } ?? false
        let activeCustomKey = activeCustomRepo.flatMap { CanonicalHFRepoID.cacheKey($0) }

        for entry in viewModel.savedCustomModels(for: recipe) {
            guard query.isEmpty
                    || entry.displayName.localizedCaseInsensitiveContains(query)
                    || entry.repoID.localizedCaseInsensitiveContains(query) else { continue }
            let isFav = viewModel.isFavoriteCustomModel(repoID: entry.repoID, recipe: recipe)
            let isCurrent = hasActiveCustom && (activeCustomKey != nil ? activeCustomKey == CanonicalHFRepoID.cacheKey(entry.repoID) : activeCustomRepo == entry.repoID)
            let cachedSpec = viewModel.customModelsByID[CanonicalHFRepoID.cacheKey(entry.repoID) ?? entry.repoID.lowercased()]
            let isReasoning = CodingAgentEndpointDescriptor.detectsReasoningSupport(modelID: entry.repoID, customModelRepoID: entry.repoID)
            let row = ComputeBrowserLocalRow(
                id: "custom:\(entry.id)",
                kind: .custom(entry),
                title: entry.displayName,
                subtitle: entry.repoID,
                isCurrentActive: isCurrent,
                isSelectedCandidate: selectedCandidate?.matches(customRepoID: entry.repoID) == true,
                isFavorite: isFav,
                isGated: cachedSpec?.requiresHFToken ?? false,
                isReasoning: isReasoning
            )
            if isFav { favorites.append(row) } else { custom.append(row) }
        }

        for spec in ComputeModelCatalog.models(for: recipe) {
            guard query.isEmpty
                    || spec.displayName.localizedCaseInsensitiveContains(query)
                    || (spec.hfRepoID?.localizedCaseInsensitiveContains(query) ?? false) else { continue }
            let isFav = viewModel.isFavoriteBuiltInModel(spec.id)
            let isCurrent = !hasActiveCustom && baseConfig.modelID == spec.id
            let isReasoning = CodingAgentEndpointDescriptor.detectsReasoningSupport(modelID: spec.id, customModelRepoID: spec.hfRepoID)
            let row = ComputeBrowserLocalRow(
                id: "builtin:\(spec.id)",
                kind: .builtIn(spec),
                title: spec.displayName,
                subtitle: spec.hfRepoID,
                isCurrentActive: isCurrent,
                isSelectedCandidate: selectedCandidate?.matches(builtInID: spec.id) == true,
                isFavorite: isFav,
                isGated: spec.requiresHFToken,
                isReasoning: isReasoning
            )
            if isFav { favorites.append(row) } else { builtIn.append(row) }
        }

        return (favorites, custom, builtIn)
    }

    private func resolveVRAMStatusInfo(
        estimate: ComputeVRAMEstimate?,
        isSameAsCurrentHotSwap: Bool,
        isFetchingMeta: Bool,
        isDark: Bool,
        green: Color
    ) -> (label: String, tint: Color) {
        if isSameAsCurrentHotSwap {
            return (l10n.computeModelBrowserRunningBadge, green)
        }
        guard let estimate else {
            return (l10n.computeHotSwapBadgeUnknownVRAM, HimalayaColor.textTertiary(isDark))
        }
        switch estimate {
        case .estimated(let b):
            if !b.fits {
                return (l10n.computeModelBrowserVRAMOverflow, HimalayaColor.statusRed(isDark))
            }
            if b.capacityGB > 0 && b.requiredGB >= b.capacityGB * ComputeModelSwapPlanner.tightUsageThresholdRatio {
                return (l10n.computeModelBrowserVRAMTight, HimalayaColor.statusAmber(isDark))
            }
            return (l10n.computeModelBrowserVRAMFitsSmooth, green)
        case .incompatibleFormat:
            return (l10n.computeHotSwapBadgeIncompatibleFormat, HimalayaColor.statusRed(isDark))
        case .unknown:
            return (l10n.computeHotSwapBadgeUnknownVRAM, isFetchingMeta ? HimalayaColor.textSecondary(isDark) : HimalayaColor.statusAmber(isDark))
        }
    }

    private func resolvedCurrentModelName(config: ComputeDraftConfig) -> String {
        if let custom = config.customModelRepoID, !custom.isEmpty {
            return viewModel.customModelEntry(repoID: custom, recipe: config.recipe)?.displayName
                ?? ComputeCustomModelEntry.defaultDisplayName(for: custom)
        }
        return viewModel.modelSpec(for: config)?.displayName ?? config.modelID
    }

    private func copyRepoID(_ repoID: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(repoID, forType: .string)
        HimalayaHaptics.success()
        HimalayaToastCenter.shared.show(l10n.copiedToast, tone: .success)
        isRepoCopied = true
        copyResetTask?.cancel()
        copyResetTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(1_200))
            if !Task.isCancelled { isRepoCopied = false }
        }
    }

    private func frozenFavoriteKeys(for items: [ComputeHFModelSearchItem], recipe: ComputeRecipe) -> Set<String> {
        var result: Set<String> = []
        result.reserveCapacity(items.count)
        for item in items where viewModel.isFavoriteCustomModel(repoID: item.repoID, recipe: recipe) {
            result.insert(CanonicalHFRepoID.cacheKey(item.repoID) ?? item.repoID.lowercased())
        }
        return result
    }

    private func openHFSearchInBrowser(query: String, recipe: ComputeRecipe) {
        var comps = URLComponents(string: "https://huggingface.co/models")
        var items: [URLQueryItem] = []
        if recipe == .llm { items.append(URLQueryItem(name: "library", value: "gguf")) }
        else if recipe == .comfyui { items.append(URLQueryItem(name: "pipeline_tag", value: "text-to-image")) }
        items.append(URLQueryItem(name: "sort", value: "trending"))
        if !query.isEmpty { items.append(URLQueryItem(name: "search", value: query)) }
        comps?.queryItems = items
        if let url = comps?.url { NSWorkspace.shared.open(url) }
    }

    private nonisolated static func microPill(_ text: String, tint: Color, isDark: Bool) -> some View {
        Text(text)
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(tint)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(tint.opacity(isDark ? 0.16 : 0.12), in: Capsule())
            .lineLimit(1)
            .fixedSize()
    }

    private func microPill(_ text: String, tint: Color, isDark: Bool) -> some View {
        Self.microPill(text, tint: tint, isDark: isDark)
    }

    private nonisolated static func categoryIcon(for category: HFModelCatalogCategory) -> String {
        switch category {
        case .myModels: "star.fill"
        case .trending: "flame.fill"
        case .reasoning: "sparkles"
        case .coding: "chevron.left.forwardslash.chevron.right"
        case .vision: "eye"
        case .trustedQuants: "checkmark.seal.fill"
        case .flux: "wand.and.stars"
        case .sdxl: "photo.stack"
        }
    }

    private nonisolated static func formatCompactCount(_ count: Int) -> String {
        let clamped = max(0, count)
        if clamped >= 1_000_000 { return String(format: "%.1fM", Double(clamped) / 1_000_000.0) }
        if clamped >= 1_000 { return String(format: "%.1fk", Double(clamped) / 1_000.0) }
        return "\(clamped)"
    }

    private nonisolated static func formatContextTokens(_ tokens: Int?) -> String? {
        guard let tokens, tokens > 0 else { return nil }
        if tokens >= 1_048_576 && tokens % 1_048_576 == 0 {
            return "\(tokens / 1_048_576)M ctx"
        }
        if tokens >= 1_000_000 {
            let m = Double(tokens) / 1_000_000.0
            return m == floor(m) ? "\(Int(m))M ctx" : String(format: "%.1fM ctx", m)
        }
        if tokens >= 1_024 {
            let k = Int((Double(tokens) / 1_024.0).rounded())
            return "\(k)K ctx"
        }
        return "\(tokens) ctx"
    }
}

// MARK: - Category Pill Atom

private struct ComputeBrowserCategoryPill: View {
    let title: String
    let systemImage: String
    let isSelected: Bool
    let isDark: Bool
    let accent: Color
    let reduceMotion: Bool
    let action: @MainActor @Sendable () -> Void

    @State private var isHovered = false

    var body: some View {
        let shape = Capsule()
        let bg: Color = isSelected
            ? accent.opacity(isDark ? 0.22 : 0.14)
            : (isHovered ? HimalayaColor.hoverNeutral(isDark) : HimalayaColor.segmentedTrack(isDark).opacity(isDark ? 0.45 : 0.55))
        let border: Color = isSelected ? accent.opacity(0.40) : HimalayaColor.borderSubtle(isDark)

        Button(action: action) {
            HStack(spacing: 5) {
                HimalayaIcon(systemImage, size: 10.5)
                    .foregroundStyle(isSelected ? accent : HimalayaColor.textTertiary(isDark))
                    .accessibilityHidden(true)
                Text(title)
                    .font(.system(size: 11.5, weight: isSelected ? .semibold : .medium))
                    .foregroundStyle(isSelected ? accent : HimalayaColor.textPrimary(isDark))
                    .lineLimit(1)
            }
            .padding(.horizontal, 10)
            .frame(height: 26)
            .background(bg, in: shape)
            .overlay(shape.strokeBorder(border, lineWidth: 1).allowsHitTesting(false))
            .contentShape(Capsule())
        }
        .buttonStyle(HimalayaPressButtonStyle())
        .himalayaKeyboardFocusRing(shape: shape)
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: isSelected)
        .onHover { isHovered = $0 }
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}
