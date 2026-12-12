import HimalayaCore
import HimalayaDesign
import SwiftUI

private struct ComputeHotSwapRowItem: Identifiable, Sendable, Equatable {
    enum BadgeTone: Sendable, Equatable { case current, neutral, tight, overflow, missingToken, unknown }
    let id: String; let title: String; let subtitle: String?; let badgeText: String; let badgeTone: BadgeTone
    let isCurrentRunning: Bool; let isSelectedCandidate: Bool; let isOverflow: Bool; let target: ComputeModelSwapTarget
}

private enum ComputeHotSwapSelection: Equatable, Sendable {
    case builtIn(modelID: String, displayName: String)
    case custom(repoID: String, displayName: String)
}

/// Dedicated In-Place Model Hot-Swap Popover (380pt, Spacious, Two-Step Confirmation).
struct ComputeHotSwapModelPopover: View {
    @Bindable var viewModel: ComputeViewModel
    let l10n: L10n

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.himalayaTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var searchText = ""
    @State private var selectedQuantization: QuantizationPreset = .auto
    @State private var selectedContextLength: ComputeContextLengthOption = .auto
    @State private var selectedChoice: ComputeHotSwapSelection?
    @State private var selectedChoiceKnownGated = false
    @State private var confirmedUnknownVRAM = false

    var body: some View {
        let isDark = colorScheme == .dark, accent = theme.accent, green = HimalayaColor.statusGreen(isDark)
        let activeConfig = viewModel.effectiveExecutionConfig, recipe = activeConfig.recipe
        let activeGPU = viewModel.activeAllocationAccelerator ?? activeConfig.accelerator
        let vramCapacityGB = viewModel.effectiveHotSwapVRAMCapacityGB
        let roundedVRAMGB = max(1, Int(vramCapacityGB.rounded())), isBusy = viewModel.isModelHotSwapInFlight
        let activeCustomRepo = activeConfig.customModelRepoID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasActiveCustom = activeCustomRepo.map { !$0.isEmpty } ?? false
        let currentModelName = resolvedCurrentModelName(config: activeConfig)

        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedCustomQuery = CanonicalHFRepoID.normalize(query)
        let savedCustoms = viewModel.savedCustomModels(for: recipe)
        let effectiveQuant: QuantizationPreset = (recipe == .llm) ? selectedQuantization : activeConfig.quantization
        let effectiveContext: ComputeContextLengthOption = (recipe == .llm) ? selectedContextLength : activeConfig.contextLength

        let built = buildSwapCatalogRows(
            recipe: recipe, activeConfig: activeConfig, activeCustomRepo: activeCustomRepo,
            hasActiveCustom: hasActiveCustom, savedCustoms: savedCustoms, query: query,
            normalizedCustomQuery: normalizedCustomQuery, effectiveQuant: effectiveQuant, effectiveContext: effectiveContext
        )
        let favoriteItems = built.favorites
        let nonFavCustom = built.nonFavCustom
        let nonFavBuiltIn = built.nonFavBuiltIn
        let adHocCustomRow = built.adHoc

        let pendingTarget = resolvedPendingTarget(
            activeConfig: activeConfig,
            effectiveQuant: effectiveQuant,
            effectiveContext: effectiveContext,
            currentModelDisplayName: currentModelName
        )
        let pendingKnownGated: Bool = (selectedChoice != nil) ? selectedChoiceKnownGated : false
        let pendingVerdict = pendingTarget != nil ? viewModel.evaluateModelSwap(pendingTarget!, confirmedUnknownVRAM: confirmedUnknownVRAM, knownGated: pendingKnownGated) : nil
        let rawPendingVerdict = pendingTarget != nil ? viewModel.evaluateModelSwap(pendingTarget!, confirmedUnknownVRAM: false, knownGated: pendingKnownGated) : nil
        let subtitleText: String = if viewModel.pipelineMachine.isChannelUnavailable { l10n.computeHotSwapSubtitleChannelUnavailable }
            else if case .failed(_, _, _, _, false, _, _) = viewModel.modelSwapMachine.state { l10n.computeHotSwapSubtitleOldStopped }
            else { l10n.computeHotSwapSubtitleOnline }

        let onSelectRow: @MainActor @Sendable (ComputeHotSwapRowItem) -> Void = { [viewModel] item in
            guard !viewModel.isModelHotSwapInFlight else { return }
            HimalayaHaptics.tap(); confirmedUnknownVRAM = false; selectedChoiceKnownGated = false
            if let customRepo = item.target.customModelRepoID {
                selectedChoice = .custom(repoID: customRepo, displayName: item.target.displayName)
                viewModel.ensureCustomModelMetadataLoaded(repoID: customRepo, recipe: recipe)
            } else {
                selectedChoice = .builtIn(modelID: item.target.modelID, displayName: item.target.displayName)
            }
        }
        let onSelectHFRepo: @MainActor @Sendable (String, Bool) -> Void = { [viewModel] repoID, isGated in
            guard !viewModel.isModelHotSwapInFlight else { return }
            guard let norm = CanonicalHFRepoID.normalize(repoID) else { return }
            HimalayaHaptics.tap(); confirmedUnknownVRAM = false; selectedChoiceKnownGated = isGated
            let displayName = viewModel.customModelEntry(repoID: norm, recipe: recipe)?.displayName ?? ComputeCustomModelEntry.defaultDisplayName(for: norm)
            selectedChoice = .custom(repoID: norm, displayName: displayName)
            viewModel.ensureCustomModelMetadataLoaded(repoID: norm, recipe: recipe)
        }
        let hasAnyLocal = !favoriteItems.isEmpty || !nonFavCustom.isEmpty || !nonFavBuiltIn.isEmpty || adHocCustomRow != nil
        let dedupedHFResults = deduplicatedHFResults(
            rawResults: viewModel.hfSearchResults, favorites: favoriteItems,
            nonFavCustom: nonFavCustom, nonFavBuiltIn: nonFavBuiltIn, adHoc: adHocCustomRow, recipe: recipe
        )

        ComputePopoverContainer(width: 380, padding: 16, spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                SentenceFlowLayout(horizontalSpacing: 8, lineSpacing: 6) {
                    Text(l10n.computeHotSwapTitle).font(.system(size: 14, weight: .semibold)).foregroundStyle(HimalayaColor.textPrimary(isDark)).fixedSize(horizontal: true, vertical: false)
                    ComputeStatusPill(text: l10n.computeHotSwapPreservedGPUBadge(gpu: activeGPU.cliFlagValue, vramGB: roundedVRAMGB), tint: green, isDark: isDark)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Text(subtitleText).font(.system(size: 12)).foregroundStyle(HimalayaColor.textSecondary(isDark)).fixedSize(horizontal: false, vertical: true)
            }

            if recipe == .llm {
                VStack(alignment: .leading, spacing: 8) {
                    ComputeQuantizationSegmentedControl(selection: $selectedQuantization, l10n: l10n, isDisabled: isBusy)
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 4) {
                            Text(l10n.computeContextLengthLabel)
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(HimalayaColor.textSecondary(isDark))
                                .lineLimit(1)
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
                        ComputeContextLengthSegmentedControl(selection: $selectedContextLength, l10n: l10n, isDisabled: isBusy)
                    }
                }
            }

            TextField(l10n.computePopModelSearchPlaceholder, text: $searchText)
                .himalayaInputChrome().accessibilityLabel(l10n.computePopModelSearchPlaceholder).disabled(isBusy)
                .onSubmit {
                    if let adHocCustomRow { onSelectRow(adHocCustomRow) }
                    else if (favoriteItems.count + nonFavCustom.count + nonFavBuiltIn.count) == 1,
                            let onlyLocal = (favoriteItems + nonFavCustom + nonFavBuiltIn).first { onSelectRow(onlyLocal) }
                    else if !hasAnyLocal, !viewModel.isSearchingHFModels, viewModel.hfSearchQuery == query,
                            dedupedHFResults.count == 1, let onlyHF = dedupedHFResults.first { onSelectHFRepo(onlyHF.repoID, onlyHF.isGated) }
                }

            HimalayaScrollView(.vertical, indicators: .overlay) {
                VStack(alignment: .leading, spacing: 10) {
                    if let adHocCustomRow { hotSwapRow(item: adHocCustomRow, isDark: isDark, accent: accent) { onSelectRow(adHocCustomRow) }.disabled(isBusy) }
                    if !favoriteItems.isEmpty { modelSection(title: l10n.computePopModelSectionFavorites, items: favoriteItems, isBusy: isBusy, isDark: isDark, accent: accent, onSelect: onSelectRow) }
                    if !nonFavCustom.isEmpty { modelSection(title: l10n.computePopModelSectionCustom, items: nonFavCustom, isBusy: isBusy, isDark: isDark, accent: accent, onSelect: onSelectRow) }
                    if !nonFavBuiltIn.isEmpty {
                        modelSection(title: (!favoriteItems.isEmpty || !nonFavCustom.isEmpty) ? l10n.computePopModelSectionRecommended : nil, items: nonFavBuiltIn, isBusy: isBusy, isDark: isDark, accent: accent, onSelect: onSelectRow)
                    }
                    if recipe == .llm && query.count >= 2 && normalizedCustomQuery == nil {
                        liveHFSearchSection(query: query, recipe: recipe, hfResults: dedupedHFResults, hasAnyLocal: hasAnyLocal, activeCustomRepo: activeCustomRepo, isBusy: isBusy, isDark: isDark, accent: accent, onSelectRepo: onSelectHFRepo)
                    } else if !query.isEmpty && !hasAnyLocal && recipe != .notebook {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(l10n.computePopModelCustomGuide).font(.system(size: 11.5)).foregroundStyle(HimalayaColor.textSecondary(isDark)).fixedSize(horizontal: false, vertical: true).padding(.horizontal, 4)
                            searchOnHFButton(query: query, recipe: recipe, isBusy: isBusy)
                        }
                    }
                }
                .padding(.vertical, 2)
            }
            .frame(maxHeight: 248)

            HimalayaRowDivider()
            confirmationFooter(activeConfig: activeConfig, currentModelDisplayName: currentModelName, pendingTarget: pendingTarget, pendingVerdict: pendingVerdict, rawPendingVerdict: rawPendingVerdict, pendingKnownGated: pendingKnownGated, vramCapacityGB: vramCapacityGB, isBusy: isBusy, isDark: isDark)
        }
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: pendingTarget)
        .onAppear {
            viewModel.clearHFModelSearch()
            selectedQuantization = viewModel.effectiveExecutionConfig.quantization
            selectedContextLength = viewModel.effectiveExecutionConfig.effectiveContextLengthPreset
            selectedChoice = nil; selectedChoiceKnownGated = false; confirmedUnknownVRAM = false
            viewModel.prefetchMissingCustomModelMetadata(for: viewModel.effectiveExecutionConfig.recipe)
        }
        .onDisappear { viewModel.clearHFModelSearch() }
        .onChange(of: selectedQuantization) { _, _ in confirmedUnknownVRAM = false }
        .onChange(of: selectedContextLength) { _, _ in confirmedUnknownVRAM = false }
        .onChange(of: searchText) { _, next in
            let currentRecipe = viewModel.effectiveExecutionConfig.recipe
            let trimmed = next.trimmingCharacters(in: .whitespacesAndNewlines)
            if let repoID = CanonicalHFRepoID.normalize(trimmed) {
                viewModel.clearHFModelSearch()
                viewModel.ensureCustomModelMetadataLoaded(repoID: repoID, recipe: currentRecipe)
            } else if currentRecipe == .llm {
                viewModel.updateHFModelSearchQuery(trimmed, recipe: .llm)
            }
        }
    }

    private func deduplicatedHFResults(
        rawResults: [ComputeHFModelSearchItem], favorites: [ComputeHotSwapRowItem],
        nonFavCustom: [ComputeHotSwapRowItem], nonFavBuiltIn: [ComputeHotSwapRowItem],
        adHoc: ComputeHotSwapRowItem?, recipe: ComputeRecipe
    ) -> [ComputeHFModelSearchItem] {
        var localRepos = Set<String>()
        for item in favorites + nonFavCustom + nonFavBuiltIn {
            if let r = item.target.customModelRepoID { localRepos.insert(r.lowercased()) }
            else if let spec = ComputeModelCatalog.model(id: item.target.modelID), spec.recipe == recipe, let r = spec.hfRepoID { localRepos.insert(r.lowercased()) }
        }
        if let r = adHoc?.target.customModelRepoID { localRepos.insert(r.lowercased()) }
        var out: [ComputeHFModelSearchItem] = []
        for item in rawResults where !localRepos.contains(item.repoID.lowercased()) { out.append(item) }
        return out
    }

    private func liveHFSearchSection(
        query: String, recipe: ComputeRecipe, hfResults: [ComputeHFModelSearchItem], hasAnyLocal: Bool, activeCustomRepo: String?, isBusy: Bool, isDark: Bool, accent: Color,
        onSelectRepo: @escaping @MainActor @Sendable (String, Bool) -> Void
    ) -> some View {
        let tokenBadgeLabel = l10n.computePopRequiresTokenBadge
        let currentTag = l10n.computeHotSwapCurrentTag
        let green = HimalayaColor.statusGreen(isDark)
        return VStack(alignment: .leading, spacing: 6) {
            if hasAnyLocal { HimalayaRowDivider() }
            HStack(spacing: 6) {
                Text(l10n.computePopModelLiveHFSectionTitle).font(.system(size: 11, weight: .semibold)).foregroundStyle(HimalayaColor.textTertiary(isDark))
                if viewModel.isSearchingHFModels {
                    LeadingIndicatorSlot(idleContent: .none, isLoading: true, isConfirmed: false, checkmarkColor: green, spinnerTint: accent)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 4)

            if !hfResults.isEmpty {
                let selectedCustomRepo: String? = if case .custom(let repo, _) = selectedChoice { repo } else { nil }
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(hfResults) { @Sendable item in
                        let isSelectedCandidate = (selectedCustomRepo == item.repoID)
                        let isCurrent = (activeCustomRepo == item.repoID)
                        let dlText = Self.formatCompactDownloads(item.downloads)
                        let a11yLabel = Self.liveHFRowAccessibilityText(repoID: item.repoID, isCurrent: isCurrent, isGated: item.isGated, downloads: dlText, currentTag: currentTag, tokenBadge: tokenBadgeLabel)
                        ComputeSelectableRow(
                            isSelected: isSelectedCandidate, isDark: isDark, cornerRadius: 8, minHeight: 32,
                            leadingPadding: 10, trailingPadding: 10, verticalPadding: 6,
                            selectedFill: accent.opacity(isDark ? 0.15 : 0.10),
                            borderColor: isSelectedCandidate ? accent.opacity(0.32) : nil,
                            usePressStyle: true, accessibilityText: a11yLabel
                        ) {
                            onSelectRepo(item.repoID, item.isGated)
                        } label: {
                            HStack(spacing: 6) {
                                if isCurrent { Circle().fill(green).frame(width: 6, height: 6).accessibilityHidden(true) }
                                Text(item.repoID).font(.system(size: 12, weight: (isSelectedCandidate || isCurrent) ? .semibold : .regular))
                                    .foregroundStyle(HimalayaColor.textPrimary(isDark)).lineLimit(1).truncationMode(.middle)
                                Spacer(minLength: 4)
                                if item.isGated {
                                    Text(tokenBadgeLabel).font(.system(size: 10, weight: .semibold)).foregroundStyle(HimalayaColor.statusAmber(isDark))
                                        .padding(.horizontal, 5).padding(.vertical, 2).background(HimalayaColor.statusAmber(isDark).opacity(0.14), in: Capsule())
                                }
                                Text(dlText).font(.system(size: 11)).monospacedDigit().foregroundStyle(HimalayaColor.textTertiary(isDark))
                            }
                        }
                        .disabled(isBusy)
                    }
                }
            } else if viewModel.isSearchingHFModels {
                Text(l10n.computePopModelSearchingHF).font(.system(size: 11.5)).foregroundStyle(HimalayaColor.textTertiary(isDark)).padding(.horizontal, 4)
            } else {
                if let err = viewModel.hfSearchError {
                    Text(err).font(.system(size: 11.5)).foregroundStyle(HimalayaColor.statusAmber(isDark)).fixedSize(horizontal: false, vertical: true).padding(.horizontal, 4)
                } else {
                    Text(hasAnyLocal ? l10n.computePopModelHFSearchNoResults : l10n.computePopModelCustomGuide)
                        .font(.system(size: 11.5)).foregroundStyle(hasAnyLocal ? HimalayaColor.textTertiary(isDark) : HimalayaColor.textSecondary(isDark))
                        .fixedSize(horizontal: false, vertical: true).padding(.horizontal, 4)
                }
                searchOnHFButton(query: query, recipe: recipe, isBusy: isBusy)
            }
        }
    }

    private func searchOnHFButton(query: String, recipe: ComputeRecipe, isBusy: Bool) -> some View {
        let label = (recipe == .llm) ? l10n.computePopModelSearchOnHF : l10n.computePopModelSearchOnHFGeneral
        return HimalayaSecondaryButton(label, systemImage: "arrow.up.right.square", isDisabled: isBusy, fullWidth: true) {
            var comps = URLComponents(string: "https://huggingface.co/models")
            var items: [URLQueryItem] = []
            if recipe == .llm { items.append(URLQueryItem(name: "library", value: "gguf")) }
            items.append(URLQueryItem(name: "sort", value: "trending"))
            if !query.isEmpty { items.append(URLQueryItem(name: "search", value: query)) }
            comps?.queryItems = items
            if let url = comps?.url { NSWorkspace.shared.open(url) }
        }
    }

    private nonisolated static func formatCompactDownloads(_ n: Int) -> String {
        if n >= 1_000_000 { return String(format: "%.1fM", Double(n) / 1_000_000.0) }
        if n >= 1_000 { return String(format: "%.1fk", Double(n) / 1_000.0) }
        return "\(max(0, n))"
    }

    private nonisolated static func liveHFRowAccessibilityText(repoID: String, isCurrent: Bool, isGated: Bool, downloads: String, currentTag: String, tokenBadge: String) -> String {
        var parts = [repoID]
        if isCurrent { parts.append(currentTag) }
        if isGated { parts.append(tokenBadge) }
        parts.append(downloads)
        return parts.joined(separator: ", ")
    }

    private func modelSection(title: String?, items: [ComputeHotSwapRowItem], isBusy: Bool, isDark: Bool, accent: Color, onSelect: @escaping @MainActor @Sendable (ComputeHotSwapRowItem) -> Void) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            if let title { Text(title).font(.system(size: 11, weight: .semibold)).foregroundStyle(HimalayaColor.textTertiary(isDark)).padding(.horizontal, 6) }
            ForEach(items) { @Sendable item in
                hotSwapRow(item: item, isDark: isDark, accent: accent) { onSelect(item) }
                    .disabled(isBusy)
            }
        }
    }

    private nonisolated func hotSwapRow(item: ComputeHotSwapRowItem, isDark: Bool, accent: Color, onSelect: @escaping @MainActor @Sendable () -> Void) -> some View {
        let green = HimalayaColor.statusGreen(isDark)
        let badgeColor: Color = switch item.badgeTone {
        case .current: green
        case .neutral: HimalayaColor.textSecondary(isDark)
        case .tight, .missingToken: HimalayaColor.statusAmber(isDark)
        case .overflow: HimalayaColor.statusRed(isDark)
        case .unknown: HimalayaColor.textTertiary(isDark)
        }
        let boldBadge = (item.badgeTone == .current || item.badgeTone == .overflow || item.badgeTone == .tight || item.badgeTone == .missingToken)
        return ComputeSelectableRow(
            isSelected: item.isSelectedCandidate, isDark: isDark, cornerRadius: 8, minHeight: 34,
            leadingPadding: 10, trailingPadding: 10, verticalPadding: 7,
            selectedFill: accent.opacity(isDark ? 0.15 : 0.10),
            borderColor: item.isSelectedCandidate ? accent.opacity(0.32) : nil,
            opacity: item.isOverflow ? 0.55 : 1.0, usePressStyle: true,
            accessibilityText: "\(item.title), \(item.badgeText)", onSelect: onSelect
        ) {
            HStack(spacing: 8) {
                if item.isCurrentRunning { Circle().fill(green).frame(width: 6, height: 6).accessibilityHidden(true) }
                VStack(alignment: .leading, spacing: 1) {
                    Text(item.title).font(.system(size: 13, weight: (item.isSelectedCandidate || item.isCurrentRunning) ? .semibold : .regular))
                        .foregroundStyle(HimalayaColor.textPrimary(isDark)).lineLimit(1).truncationMode(.middle)
                    if let sub = item.subtitle, !sub.isEmpty {
                        Text(sub).font(.system(size: 11)).foregroundStyle(HimalayaColor.textTertiary(isDark)).lineLimit(1).truncationMode(.middle)
                    }
                }
                Spacer(minLength: 8)
                Text(item.badgeText).font(.system(size: 11.5, weight: boldBadge ? .semibold : .regular)).monospacedDigit()
                    .foregroundStyle(badgeColor).lineLimit(1).fixedSize()
            }
        }
    }

    private func buildSwapCatalogRows(
        recipe: ComputeRecipe, activeConfig: ComputeDraftConfig, activeCustomRepo: String?,
        hasActiveCustom: Bool, savedCustoms: [ComputeCustomModelEntry], query: String,
        normalizedCustomQuery: String?, effectiveQuant: QuantizationPreset, effectiveContext: ComputeContextLengthOption
    ) -> (favorites: [ComputeHotSwapRowItem], nonFavCustom: [ComputeHotSwapRowItem], nonFavBuiltIn: [ComputeHotSwapRowItem], adHoc: ComputeHotSwapRowItem?) {
        var favoriteItems: [ComputeHotSwapRowItem] = []
        var nonFavCustom: [ComputeHotSwapRowItem] = []
        var nonFavBuiltIn: [ComputeHotSwapRowItem] = []
        let activeCustomKey = activeCustomRepo.flatMap { CanonicalHFRepoID.cacheKey($0) }
        for entry in savedCustoms {
            guard query.isEmpty || entry.displayName.localizedCaseInsensitiveContains(query) || entry.repoID.localizedCaseInsensitiveContains(query) else { continue }
            let target = ComputeModelSwapTarget(recipe: recipe, modelID: activeConfig.modelID, customModelRepoID: entry.repoID, quantization: effectiveQuant, contextLength: effectiveContext, displayName: entry.displayName)
            let isCurrent = hasActiveCustom && (activeCustomKey != nil ? activeCustomKey == CanonicalHFRepoID.cacheKey(entry.repoID) : activeCustomRepo == entry.repoID)
            let row = makeHotSwapRow(id: "custom:\(entry.id)", choice: .custom(repoID: entry.repoID, displayName: entry.displayName), title: entry.displayName, sub: entry.displayName == entry.repoID ? nil : entry.repoID, target: target, isCurrent: isCurrent, activeConfig: activeConfig)
            if viewModel.isFavoriteCustomModel(repoID: entry.repoID, recipe: recipe) { favoriteItems.append(row) } else { nonFavCustom.append(row) }
        }
        for spec in ComputeModelCatalog.models(for: recipe) {
            guard query.isEmpty || spec.displayName.localizedCaseInsensitiveContains(query) || (spec.hfRepoID?.localizedCaseInsensitiveContains(query) ?? false) else { continue }
            let target = ComputeModelSwapTarget(recipe: recipe, modelID: spec.id, customModelRepoID: nil, quantization: effectiveQuant, contextLength: effectiveContext, displayName: spec.displayName)
            let row = makeHotSwapRow(id: "builtin:\(spec.id)", choice: .builtIn(modelID: spec.id, displayName: spec.displayName), title: spec.displayName, sub: nil, target: target, isCurrent: !hasActiveCustom && activeConfig.modelID == spec.id, activeConfig: activeConfig)
            if viewModel.isFavoriteBuiltInModel(spec.id) { favoriteItems.append(row) } else { nonFavBuiltIn.append(row) }
        }
        var adHoc: ComputeHotSwapRowItem? = nil
        if let repoID = normalizedCustomQuery, viewModel.customModelEntry(repoID: repoID, recipe: recipe) == nil {
            let displayName = ComputeCustomModelEntry.defaultDisplayName(for: repoID)
            let target = ComputeModelSwapTarget(recipe: recipe, modelID: activeConfig.modelID, customModelRepoID: repoID, quantization: effectiveQuant, contextLength: effectiveContext, displayName: displayName)
            let isCurrent = hasActiveCustom && (activeCustomKey != nil ? activeCustomKey == CanonicalHFRepoID.cacheKey(repoID) : activeCustomRepo == repoID)
            adHoc = makeHotSwapRow(id: "adhoc:\(repoID)", choice: .custom(repoID: repoID, displayName: displayName), title: "\(l10n.computeHotSwapUseCustomRepoPrefix): \(displayName)", sub: repoID, target: target, isCurrent: isCurrent, activeConfig: activeConfig)
        }
        return (favoriteItems, nonFavCustom, nonFavBuiltIn, adHoc)
    }

    private func makeHotSwapRow(
        id: String, choice: ComputeHotSwapSelection, title: String, sub: String?,
        target: ComputeModelSwapTarget, isCurrent: Bool, activeConfig: ComputeDraftConfig
    ) -> ComputeHotSwapRowItem {
        let verdict = viewModel.evaluateModelSwap(target, confirmedUnknownVRAM: false)
        let (badge, tone, overflow) = Self.resolveBadge(verdict: verdict, isCurrentModel: isCurrent, isSameExact: target.matches(activeConfig), l10n: l10n)
        return ComputeHotSwapRowItem(id: id, title: title, subtitle: sub, badgeText: badge, badgeTone: tone, isCurrentRunning: isCurrent, isSelectedCandidate: selectedChoice == choice, isOverflow: overflow, target: target)
    }

    @ViewBuilder
    private func confirmationFooter(
        activeConfig: ComputeDraftConfig, currentModelDisplayName: String, pendingTarget: ComputeModelSwapTarget?,
        pendingVerdict: ComputeModelSwapVRAMVerdict?, rawPendingVerdict: ComputeModelSwapVRAMVerdict?,
        pendingKnownGated: Bool, vramCapacityGB: Double, isBusy: Bool, isDark: Bool
    ) -> some View {
        if let target = pendingTarget, let verdict = pendingVerdict, verdict != .sameAsCurrent {
            let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
            let activeEffectiveContext = activeConfig.effectiveContextLengthPreset
            let includeCtx = activeConfig.recipe == .llm && (activeEffectiveContext != target.contextLength || activeEffectiveContext != .auto || target.contextLength != .auto)
            let fromLabel = formattedSummaryName(name: currentModelDisplayName, recipe: activeConfig.recipe, quant: activeConfig.quantization, contextLength: includeCtx ? activeEffectiveContext : nil)
            let toLabel = formattedSummaryName(name: target.displayName, recipe: target.recipe, quant: target.quantization, contextLength: includeCtx ? target.contextLength : nil)
            let isUnknown: Bool = if case .requiresUnknownVRAMConfirmation = rawPendingVerdict { true } else { false }

            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("\(fromLabel) → \(toLabel)").font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(HimalayaColor.textPrimary(isDark)).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 4)
                    if let b = verdict.estimate?.breakdown {
                        Text(String(format: "%.1f / %.0f GB", b.requiredGB, b.capacityGB))
                            .font(.system(size: 11.5, weight: .medium)).monospacedDigit()
                            .foregroundStyle(verdict.isHardBlocked ? HimalayaColor.statusRed(isDark) : (verdict.isTightWarning ? HimalayaColor.statusAmber(isDark) : HimalayaColor.textSecondary(isDark)))
                            .fixedSize()
                    }
                }
                let isFetchingTargetMeta = target.customModelRepoID.map { viewModel.isFetchingModelMetadata(for: $0) } ?? false
                if isUnknown {
                    if isFetchingTargetMeta {
                        HStack(spacing: 6) {
                            LeadingIndicatorSlot(idleContent: .none, isLoading: true, isConfirmed: false, checkmarkColor: HimalayaColor.statusGreen(isDark), spinnerTint: theme.accent)
                            Text(l10n.computeVRAMFetchingLegend).font(.system(size: 11.5)).foregroundStyle(HimalayaColor.textSecondary(isDark))
                        }
                    } else {
                        HStack(spacing: 8) {
                            Toggle(l10n.computeHotSwapConfirmUnknownToggle, isOn: $confirmedUnknownVRAM).labelsHidden().toggleStyle(HimalayaSwitchToggleStyle()).disabled(isBusy)
                            Text(l10n.computeHotSwapConfirmUnknownToggle).font(.system(size: 11.5)).foregroundStyle(HimalayaColor.textSecondary(isDark)).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                switch verdict {
                case .vramOverflow(let est):
                    Text(l10n.computeHotSwapBlockedOverflowReason(requiredGB: est.breakdown.map { String(format: "%.1f", $0.requiredGB) } ?? "?", capacityGB: String(format: "%.0f", est.breakdown?.capacityGB ?? vramCapacityGB)))
                        .font(.system(size: 11.5, weight: .medium)).foregroundStyle(HimalayaColor.statusRed(isDark)).fixedSize(horizontal: false, vertical: true)
                case .incompatibleModelFormat:
                    Text(l10n.computeHotSwapBlockedIncompatibleFormatReason)
                        .font(.system(size: 11.5, weight: .medium)).foregroundStyle(HimalayaColor.statusRed(isDark)).fixedSize(horizontal: false, vertical: true)
                case .missingHFToken(let modelName):
                    HStack(alignment: .center, spacing: 8) {
                        Text(l10n.computeHotSwapBlockedMissingTokenReason(modelName: modelName)).font(.system(size: 11.5, weight: .medium)).foregroundStyle(HimalayaColor.statusAmber(isDark)).fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 4)
                        HimalayaSecondaryButton(l10n.computeHotSwapConfigureTokenLink) { viewModel.sendUXEvent(.closePopover); viewModel.presentSheet(.secretEditor(.huggingFace)) }
                    }
                case .allowedWithTightWarning:
                    Text(l10n.computeHotSwapTightHint).font(.system(size: 11.5)).foregroundStyle(HimalayaColor.statusAmber(isDark)).fixedSize(horizontal: false, vertical: true)
                default: EmptyView()
                }
                HStack {
                    Spacer(minLength: 0)
                    HimalayaPrimaryButton(l10n.computeHotSwapActionButton, systemImage: "arrow.triangle.2.circlepath", isDisabled: !verdict.isAllowed || isBusy) {
                        // Phase 2: Validate and start swap BEFORE persisting custom model entry so blocked/rejected swaps never pollute saved list.
                        let started = viewModel.startModelHotSwap(target: target, confirmedUnknownVRAM: confirmedUnknownVRAM, knownGated: pendingKnownGated)
                        if started, let customRepo = target.customModelRepoID, viewModel.customModelEntry(repoID: customRepo, recipe: target.recipe) == nil {
                            _ = viewModel.addCustomModel(repoID: customRepo, displayName: target.displayName, recipe: target.recipe, selectImmediately: false)
                        }
                    }
                }
            }
            .padding(12)
            .background(HimalayaColor.segmentedTrack(isDark).opacity(isDark ? 0.52 : 0.44), in: shape)
            .overlay(shape.strokeBorder(HimalayaColor.borderSubtle(isDark), lineWidth: 1).allowsHitTesting(false))
        } else {
            let currentTarget = ComputeModelSwapTarget.fromConfig(activeConfig, displayName: currentModelDisplayName)
            let reloadVerdict = viewModel.evaluateModelSwap(currentTarget, confirmedUnknownVRAM: true, allowReloadCurrent: true)
            HStack(spacing: 8) {
                Text(l10n.computeHotSwapSelectHint).font(.system(size: 12)).foregroundStyle(HimalayaColor.textTertiary(isDark))
                    .frame(maxWidth: .infinity, alignment: .leading).fixedSize(horizontal: false, vertical: true)
                if activeConfig.recipe.supportsModelHotSwap && reloadVerdict.isAllowed {
                    HimalayaSecondaryButton(l10n.computeHotSwapReloadCurrentButton, systemImage: "arrow.clockwise", isDisabled: isBusy) {
                        viewModel.startModelHotSwap(target: currentTarget, confirmedUnknownVRAM: true, allowReloadCurrent: true)
                    }
                }
            }
            .padding(.horizontal, 4).padding(.vertical, 2)
        }
    }

    private func resolvedPendingTarget(
        activeConfig: ComputeDraftConfig,
        effectiveQuant: QuantizationPreset,
        effectiveContext: ComputeContextLengthOption,
        currentModelDisplayName: String
    ) -> ComputeModelSwapTarget? {
        if let choice = selectedChoice {
            let target: ComputeModelSwapTarget = switch choice {
            case .builtIn(let id, let name):
                ComputeModelSwapTarget(recipe: activeConfig.recipe, modelID: id, customModelRepoID: nil, quantization: effectiveQuant, contextLength: effectiveContext, displayName: name)
            case .custom(let repo, let name):
                ComputeModelSwapTarget(recipe: activeConfig.recipe, modelID: activeConfig.modelID, customModelRepoID: repo, quantization: effectiveQuant, contextLength: effectiveContext, displayName: name)
            }
            return target.matches(activeConfig) ? nil : target
        }
        guard activeConfig.recipe == .llm && (effectiveQuant != activeConfig.quantization || effectiveContext != activeConfig.effectiveContextLengthPreset) else { return nil }
        return ComputeModelSwapTarget(
            recipe: activeConfig.recipe, modelID: activeConfig.modelID,
            customModelRepoID: activeConfig.customModelRepoID,
            quantization: effectiveQuant, contextLength: effectiveContext,
            displayName: currentModelDisplayName
        )
    }

    private func resolvedCurrentModelName(config: ComputeDraftConfig) -> String {
        if let custom = config.customModelRepoID, !custom.isEmpty {
            return viewModel.customModelEntry(repoID: custom, recipe: config.recipe)?.displayName ?? ComputeCustomModelEntry.defaultDisplayName(for: custom)
        }
        return viewModel.modelSpec(for: config)?.displayName ?? config.modelID
    }

    private func formattedSummaryName(name: String, recipe: ComputeRecipe, quant: QuantizationPreset, contextLength: ComputeContextLengthOption?) -> String {
        guard recipe == .llm else { return name }
        let quantLabel = quant == .auto ? l10n.computePopQuantAuto : quant.rawValue
        if let contextLength {
            return "\(name) (\(quantLabel) · \(l10n.computeContextLengthOptionLabel(contextLength)))"
        }
        return "\(name) (\(quantLabel))"
    }

    private static func resolveBadge(verdict: ComputeModelSwapVRAMVerdict, isCurrentModel: Bool, isSameExact: Bool, l10n: L10n) -> (String, ComputeHotSwapRowItem.BadgeTone, Bool) {
        if isSameExact { return (l10n.computeHotSwapCurrentTag, .current, false) }
        switch verdict {
        case .sameAsCurrent: return (l10n.computeHotSwapCurrentTag, .current, false)
        case .allowed(let est):
            if let req = est.breakdown?.requiredGB { return (String(format: "%.1f GB", req), .neutral, false) }
            return (isCurrentModel ? l10n.computeHotSwapCurrentTag : l10n.computeHotSwapBadgeUnknownVRAM, isCurrentModel ? .current : .unknown, false)
        case .allowedWithTightWarning(let est): return (l10n.computeHotSwapBadgeTight(gb: est.breakdown.map { String(format: "%.1f", $0.requiredGB) } ?? "?"), .tight, false)
        case .vramOverflow(let est): return (l10n.computeHotSwapBadgeOverflow(gb: est.breakdown.map { String(format: "%.1f", $0.requiredGB) } ?? "?"), .overflow, true)
        case .missingHFToken: return (l10n.computeHotSwapBadgeNeedsHFToken, .missingToken, false)
        case .incompatibleModelFormat: return (l10n.computeHotSwapBadgeIncompatibleFormat, .overflow, true)
        case .requiresUnknownVRAMConfirmation: return (l10n.computeHotSwapBadgeUnknownVRAM, .unknown, false)
        case .unsupportedRecipe, .recipeMismatch: return ("—", .unknown, true)
        }
    }
}
