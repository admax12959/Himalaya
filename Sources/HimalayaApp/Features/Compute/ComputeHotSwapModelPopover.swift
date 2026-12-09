import HimalayaCore
import HimalayaDesign
import SwiftUI

// MARK: - DisplayLink-Safe Precomputed Hot-Swap Row Model

private struct ComputeHotSwapRowItem: Identifiable, Sendable, Equatable {
    enum BadgeTone: Sendable, Equatable {
        case current
        case neutral
        case tight
        case overflow
        case missingToken
        case unknown
    }

    let id: String
    let title: String
    let subtitle: String?
    let badgeText: String
    let badgeTone: BadgeTone
    let isCurrentRunning: Bool
    let isSelectedCandidate: Bool
    let isOverflow: Bool
    let target: ComputeModelSwapTarget
}

private enum ComputeHotSwapSelection: Equatable, Sendable {
    case builtIn(modelID: String, displayName: String)
    case custom(repoID: String, displayName: String)
}

// MARK: - Dedicated In-Place Model Hot-Swap Popover (380pt, Spacious, Two-Step Confirmation)

struct ComputeHotSwapModelPopover: View {
    @Bindable var viewModel: ComputeViewModel
    let l10n: L10n

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.himalayaTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var searchText = ""
    @State private var selectedQuantization: QuantizationPreset = .auto
    @State private var selectedChoice: ComputeHotSwapSelection?
    @State private var confirmedUnknownVRAM = false

    var body: some View {
        let isDark = colorScheme == .dark
        let accent = theme.accent
        let green = HimalayaColor.statusGreen(isDark)
        let activeConfig = viewModel.effectiveExecutionConfig
        let recipe = activeConfig.recipe
        let activeGPU = viewModel.activeAllocationAccelerator ?? activeConfig.accelerator
        let vramCapacityGB = viewModel.effectiveHotSwapVRAMCapacityGB
        let roundedVRAMGB = max(1, Int(vramCapacityGB.rounded()))
        let isBusy = viewModel.isModelHotSwapInFlight

        let activeCustomRepo = activeConfig.customModelRepoID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasActiveCustom = activeCustomRepo.map { !$0.isEmpty } ?? false
        let currentModelDisplayName = resolvedCurrentModelName(config: activeConfig)

        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedCustomQuery = ComputeCustomModelEntry.normalizedRepoID(query)
        let savedCustoms = viewModel.savedCustomModels(for: recipe)
        let builtInModels = ComputeModelCatalog.models(for: recipe)
        let effectiveQuant: QuantizationPreset = (recipe == .llm) ? selectedQuantization : activeConfig.quantization

        let matchesQuery: (String, String?) -> Bool = { title, subtitle in
            guard !query.isEmpty else { return true }
            if title.localizedCaseInsensitiveContains(query) { return true }
            if let subtitle, subtitle.localizedCaseInsensitiveContains(query) { return true }
            return false
        }

        let makeRowItem: (
            String,
            ComputeHotSwapSelection,
            String,
            String?,
            ComputeModelSwapTarget,
            Bool
        ) -> ComputeHotSwapRowItem = { id, choice, title, subtitle, target, isCurrentModel in
            let isSameExact = target.matches(activeConfig)
            let isSelected = (selectedChoice == choice)
            let verdict = viewModel.evaluateModelSwap(target, confirmedUnknownVRAM: false)
            let (badgeText, badgeTone, isOverflow) = Self.resolveBadge(
                verdict: verdict,
                isCurrentModel: isCurrentModel,
                isSameExact: isSameExact,
                l10n: l10n
            )
            return ComputeHotSwapRowItem(
                id: id,
                title: title,
                subtitle: subtitle,
                badgeText: badgeText,
                badgeTone: badgeTone,
                isCurrentRunning: isCurrentModel,
                isSelectedCandidate: isSelected,
                isOverflow: isOverflow,
                target: target
            )
        }

        let builtInRows: [(isFav: Bool, item: ComputeHotSwapRowItem)] = builtInModels.compactMap { spec in
            guard matchesQuery(spec.displayName, spec.hfRepoID) else { return nil }
            let choice = ComputeHotSwapSelection.builtIn(modelID: spec.id, displayName: spec.displayName)
            let target = ComputeModelSwapTarget(
                recipe: recipe,
                modelID: spec.id,
                customModelRepoID: nil,
                quantization: effectiveQuant,
                displayName: spec.displayName
            )
            let isCurrentModel = !hasActiveCustom && activeConfig.modelID == spec.id
            let item = makeRowItem(
                "builtin:\(spec.id)",
                choice,
                spec.displayName,
                nil,
                target,
                isCurrentModel
            )
            return (viewModel.isFavoriteBuiltInModel(spec.id), item)
        }

        let customRows: [(isFav: Bool, item: ComputeHotSwapRowItem)] = savedCustoms.compactMap { entry in
            guard matchesQuery(entry.displayName, entry.repoID) else { return nil }
            let subtitle: String? = entry.displayName == entry.repoID ? nil : entry.repoID
            let choice = ComputeHotSwapSelection.custom(repoID: entry.repoID, displayName: entry.displayName)
            let target = ComputeModelSwapTarget(
                recipe: recipe,
                modelID: activeConfig.modelID,
                customModelRepoID: entry.repoID,
                quantization: effectiveQuant,
                displayName: entry.displayName
            )
            let isCurrentModel = hasActiveCustom && activeCustomRepo == entry.repoID
            let item = makeRowItem(
                "custom:\(entry.id)",
                choice,
                entry.displayName,
                subtitle,
                target,
                isCurrentModel
            )
            return (viewModel.isFavoriteCustomModel(repoID: entry.repoID, recipe: recipe), item)
        }

        let adHocCustomRow: ComputeHotSwapRowItem? = {
            guard let repoID = normalizedCustomQuery,
                  !savedCustoms.contains(where: { $0.repoID == repoID })
            else {
                return nil
            }
            let displayName = ComputeCustomModelEntry.defaultDisplayName(for: repoID)
            let choice = ComputeHotSwapSelection.custom(repoID: repoID, displayName: displayName)
            let target = ComputeModelSwapTarget(
                recipe: recipe,
                modelID: activeConfig.modelID,
                customModelRepoID: repoID,
                quantization: effectiveQuant,
                displayName: displayName
            )
            let isCurrentModel = hasActiveCustom && activeCustomRepo == repoID
            return makeRowItem(
                "adhoc:\(repoID)",
                choice,
                "\(l10n.computeHotSwapUseCustomRepoPrefix): \(displayName)",
                repoID,
                target,
                isCurrentModel
            )
        }()

        let favoriteItems = customRows.filter(\.isFav).map(\.item) + builtInRows.filter(\.isFav).map(\.item)
        let nonFavoriteCustomItems = customRows.filter { !$0.isFav }.map(\.item)
        let nonFavoriteBuiltInItems = builtInRows.filter { !$0.isFav }.map(\.item)

        // Resolve the active confirmation target (either explicitly chosen candidate, or quant-only change on current model)
        let pendingTarget: ComputeModelSwapTarget? = resolvedPendingTarget(
            activeConfig: activeConfig,
            effectiveQuant: effectiveQuant,
            currentModelDisplayName: currentModelDisplayName
        )
        let pendingVerdict: ComputeModelSwapVRAMVerdict? = pendingTarget.map { target in
            viewModel.evaluateModelSwap(target, confirmedUnknownVRAM: confirmedUnknownVRAM)
        }
        let rawPendingVerdict: ComputeModelSwapVRAMVerdict? = pendingTarget.map { target in
            viewModel.evaluateModelSwap(target, confirmedUnknownVRAM: false)
        }

        let subtitleText: String = {
            if viewModel.pipelineMachine.isChannelUnavailable {
                return l10n.computeHotSwapSubtitleChannelUnavailable
            }
            if case .failed(_, _, _, _, false, _) = viewModel.modelSwapMachine.state {
                return l10n.computeHotSwapSubtitleOldStopped
            }
            return l10n.computeHotSwapSubtitleOnline
        }()

        let onSelectRow: @MainActor @Sendable (ComputeHotSwapRowItem) -> Void = { [viewModel] item in
            HimalayaHaptics.tap()
            confirmedUnknownVRAM = false
            if let customRepo = item.target.customModelRepoID {
                selectedChoice = .custom(repoID: customRepo, displayName: item.target.displayName)
                viewModel.ensureCustomModelMetadataLoaded(repoID: customRepo, recipe: recipe)
            } else {
                selectedChoice = .builtIn(modelID: item.target.modelID, displayName: item.target.displayName)
            }
        }

        let pillShape = Capsule()

        VStack(alignment: .leading, spacing: 12) {
            // 1. Header: Title + Preserved GPU Status Pill (wraps cleanly on long locales without truncation)
            VStack(alignment: .leading, spacing: 6) {
                SentenceFlowLayout(horizontalSpacing: 8, lineSpacing: 6) {
                    Text(l10n.computeHotSwapTitle)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(HimalayaColor.textPrimary(isDark))
                        .fixedSize(horizontal: true, vertical: false)

                    HStack(spacing: 5) {
                        Circle()
                            .fill(green)
                            .frame(width: 6, height: 6)
                            .accessibilityHidden(true)
                        Text(l10n.computeHotSwapPreservedGPUBadge(gpu: activeGPU.cliFlagValue, vramGB: roundedVRAMGB))
                            .font(.system(size: 11.5, weight: .semibold))
                            .monospacedDigit()
                            .foregroundStyle(green)
                            .lineLimit(1)
                    }
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(green.opacity(isDark ? 0.14 : 0.10), in: pillShape)
                    .overlay(pillShape.strokeBorder(green.opacity(0.28), lineWidth: 1))
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                Text(subtitleText)
                    .font(.system(size: 12))
                    .foregroundStyle(HimalayaColor.textSecondary(isDark))
                    .fixedSize(horizontal: false, vertical: true)
            }

            // 2. Quantization Segmented Control (LLM only — supports quant-only hot-swap)
            if recipe == .llm {
                let quantOptions: [HimalayaSegmentedOption<QuantizationPreset>] = [
                    HimalayaSegmentedOption(.auto, title: l10n.computePopQuantAuto),
                    HimalayaSegmentedOption(.q8_0, title: "Q8_0"),
                    HimalayaSegmentedOption(.q6_K, title: "Q6_K"),
                    HimalayaSegmentedOption(.q4_K_M, title: "Q4_K_M")
                ]
                HimalayaSegmentedControl(
                    options: quantOptions,
                    selection: $selectedQuantization
                )
                .disabled(isBusy)
            }

            // 3. Search Field (filter catalog or enter custom owner/repo directly)
            TextField(l10n.computePopModelSearchPlaceholder, text: $searchText)
                .himalayaInputChrome()
                .accessibilityLabel(l10n.computePopModelSearchPlaceholder)
                .disabled(isBusy)
                .onSubmit {
                    if let adHocCustomRow {
                        onSelectRow(adHocCustomRow)
                    }
                }

            // 4. Grouped Model List with Dynamic VRAM Compatibility Badges (DisplayLink-Safe)
            HimalayaScrollView(.vertical, indicators: .overlay) {
                VStack(alignment: .leading, spacing: 10) {
                    if let adHocCustomRow {
                        ComputeHotSwapRowView(
                            item: adHocCustomRow,
                            isDark: isDark,
                            accent: accent,
                            onSelect: { onSelectRow(adHocCustomRow) }
                        )
                    }

                    if !favoriteItems.isEmpty {
                        modelSection(
                            title: l10n.computePopModelSectionFavorites,
                            items: favoriteItems,
                            isDark: isDark,
                            accent: accent,
                            onSelect: onSelectRow
                        )
                    }

                    if !nonFavoriteCustomItems.isEmpty {
                        modelSection(
                            title: l10n.computePopModelSectionCustom,
                            items: nonFavoriteCustomItems,
                            isDark: isDark,
                            accent: accent,
                            onSelect: onSelectRow
                        )
                    }

                    if !nonFavoriteBuiltInItems.isEmpty {
                        modelSection(
                            title: (!favoriteItems.isEmpty || !nonFavoriteCustomItems.isEmpty)
                                ? l10n.computePopModelSectionRecommended
                                : nil,
                            items: nonFavoriteBuiltInItems,
                            isDark: isDark,
                            accent: accent,
                            onSelect: onSelectRow
                        )
                    }
                }
                .padding(.vertical, 2)
            }
            .frame(maxHeight: 248)

            HimalayaRowDivider()

            // 5. Two-Step Confirmation Footer (prevents accidental destructive clicks)
            confirmationFooter(
                activeConfig: activeConfig,
                currentModelDisplayName: currentModelDisplayName,
                pendingTarget: pendingTarget,
                pendingVerdict: pendingVerdict,
                rawPendingVerdict: rawPendingVerdict,
                vramCapacityGB: vramCapacityGB,
                isBusy: isBusy,
                isDark: isDark
            )
        }
        .padding(16)
        .frame(width: 380)
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: pendingTarget)
        .onAppear {
            selectedQuantization = viewModel.effectiveExecutionConfig.quantization
            selectedChoice = nil
            confirmedUnknownVRAM = false
            viewModel.prefetchMissingCustomModelMetadata(for: viewModel.effectiveExecutionConfig.recipe)
        }
        .onChange(of: selectedQuantization) { _, _ in
            confirmedUnknownVRAM = false
        }
        .onChange(of: searchText) { _, next in
            if let repoID = ComputeCustomModelEntry.normalizedRepoID(next) {
                viewModel.ensureCustomModelMetadataLoaded(
                    repoID: repoID,
                    recipe: viewModel.effectiveExecutionConfig.recipe
                )
            }
        }
    }

    @ViewBuilder
    private func modelSection(
        title: String?,
        items: [ComputeHotSwapRowItem],
        isDark: Bool,
        accent: Color,
        onSelect: @escaping @MainActor @Sendable (ComputeHotSwapRowItem) -> Void
    ) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            if let title {
                Text(title)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(HimalayaColor.textTertiary(isDark))
                    .padding(.horizontal, 6)
            }
            ForEach(items) { @Sendable item in
                ComputeHotSwapRowView(
                    item: item,
                    isDark: isDark,
                    accent: accent,
                    onSelect: { onSelect(item) }
                )
            }
        }
    }

    @ViewBuilder
    private func confirmationFooter(
        activeConfig: ComputeDraftConfig,
        currentModelDisplayName: String,
        pendingTarget: ComputeModelSwapTarget?,
        pendingVerdict: ComputeModelSwapVRAMVerdict?,
        rawPendingVerdict: ComputeModelSwapVRAMVerdict?,
        vramCapacityGB: Double,
        isBusy: Bool,
        isDark: Bool
    ) -> some View {
        if let target = pendingTarget,
           let verdict = pendingVerdict,
           verdict != .sameAsCurrent
        {
            let containerShape = RoundedRectangle(cornerRadius: 10, style: .continuous)
            let fromLabel = formattedSummaryName(
                name: currentModelDisplayName,
                recipe: activeConfig.recipe,
                quant: activeConfig.quantization
            )
            let toLabel = formattedSummaryName(
                name: target.displayName,
                recipe: target.recipe,
                quant: target.quantization
            )
            let vramCompareText: String? = {
                if let breakdown = verdict.estimate?.breakdown {
                    return String(format: "%.1f / %.0f GB", breakdown.requiredGB, breakdown.capacityGB)
                }
                return nil
            }()
            let isUnknownVRAMTarget: Bool = {
                if case .requiresUnknownVRAMConfirmation = rawPendingVerdict {
                    return true
                }
                return false
            }()

            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("\(fromLabel) → \(toLabel)")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(HimalayaColor.textPrimary(isDark))
                        .lineLimit(1)
                        .truncationMode(.middle)

                    Spacer(minLength: 4)

                    if let vramCompareText {
                        Text(vramCompareText)
                            .font(.system(size: 11.5, weight: .medium))
                            .monospacedDigit()
                            .foregroundStyle(
                                verdict.isHardBlocked
                                    ? HimalayaColor.statusRed(isDark)
                                    : (verdict.isTightWarning
                                        ? HimalayaColor.statusAmber(isDark)
                                        : HimalayaColor.textSecondary(isDark))
                            )
                            .fixedSize()
                    }
                }

                if isUnknownVRAMTarget {
                    HStack(spacing: 8) {
                        Toggle(l10n.computeHotSwapConfirmUnknownToggle, isOn: $confirmedUnknownVRAM)
                            .labelsHidden()
                            .toggleStyle(HimalayaSwitchToggleStyle())
                            .disabled(isBusy)
                        Text(l10n.computeHotSwapConfirmUnknownToggle)
                            .font(.system(size: 11.5))
                            .foregroundStyle(HimalayaColor.textSecondary(isDark))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                switch verdict {
                case .vramOverflow(let est):
                    let req = est.breakdown.map { String(format: "%.1f", $0.requiredGB) } ?? "?"
                    let cap = String(format: "%.0f", est.breakdown?.capacityGB ?? vramCapacityGB)
                    Text(l10n.computeHotSwapBlockedOverflowReason(requiredGB: req, capacityGB: cap))
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(HimalayaColor.statusRed(isDark))
                        .fixedSize(horizontal: false, vertical: true)

                case .missingHFToken(let modelName):
                    HStack(alignment: .center, spacing: 8) {
                        Text(l10n.computeHotSwapBlockedMissingTokenReason(modelName: modelName))
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(HimalayaColor.statusAmber(isDark))
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 4)
                        HimalayaSecondaryButton(l10n.computeHotSwapConfigureTokenLink) {
                            viewModel.sendUXEvent(.closePopover)
                            viewModel.presentSheet(.secretEditor(.huggingFace))
                        }
                    }

                case .allowedWithTightWarning:
                    Text(l10n.computeHotSwapTightHint)
                        .font(.system(size: 11.5))
                        .foregroundStyle(HimalayaColor.statusAmber(isDark))
                        .fixedSize(horizontal: false, vertical: true)

                case .allowed, .requiresUnknownVRAMConfirmation, .unsupportedRecipe, .recipeMismatch, .sameAsCurrent:
                    EmptyView()
                }

                HStack {
                    Spacer(minLength: 0)
                    HimalayaPrimaryButton(
                        l10n.computeHotSwapActionButton,
                        systemImage: "arrow.triangle.2.circlepath"
                    ) {
                        if let customRepo = target.customModelRepoID,
                           !viewModel.savedCustomModels(for: target.recipe).contains(where: { $0.repoID == customRepo })
                        {
                            _ = viewModel.addCustomModel(
                                repoID: customRepo,
                                displayName: target.displayName,
                                recipe: target.recipe,
                                selectImmediately: false
                            )
                        }
                        viewModel.startModelHotSwap(
                            target: target,
                            confirmedUnknownVRAM: confirmedUnknownVRAM
                        )
                    }
                    .disabled(!verdict.isAllowed || isBusy)
                }
            }
            .padding(12)
            .background(
                HimalayaColor.segmentedTrack(isDark).opacity(isDark ? 0.52 : 0.44),
                in: containerShape
            )
            .overlay(
                containerShape.strokeBorder(
                    HimalayaColor.borderSubtle(isDark),
                    lineWidth: 1
                )
            )
        } else {
            Text(l10n.computeHotSwapSelectHint)
                .font(.system(size: 12))
                .foregroundStyle(HimalayaColor.textTertiary(isDark))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 4)
                .padding(.vertical, 2)
        }
    }

    private func resolvedPendingTarget(
        activeConfig: ComputeDraftConfig,
        effectiveQuant: QuantizationPreset,
        currentModelDisplayName: String
    ) -> ComputeModelSwapTarget? {
        if let choice = selectedChoice {
            switch choice {
            case .builtIn(let modelID, let displayName):
                let target = ComputeModelSwapTarget(
                    recipe: activeConfig.recipe,
                    modelID: modelID,
                    customModelRepoID: nil,
                    quantization: effectiveQuant,
                    displayName: displayName
                )
                return target.matches(activeConfig) ? nil : target

            case .custom(let repoID, let displayName):
                let target = ComputeModelSwapTarget(
                    recipe: activeConfig.recipe,
                    modelID: activeConfig.modelID,
                    customModelRepoID: repoID,
                    quantization: effectiveQuant,
                    displayName: displayName
                )
                return target.matches(activeConfig) ? nil : target
            }
        }

        // Quantization-only swap on the currently running LLM model
        if activeConfig.recipe == .llm && effectiveQuant != activeConfig.quantization {
            return ComputeModelSwapTarget(
                recipe: activeConfig.recipe,
                modelID: activeConfig.modelID,
                customModelRepoID: activeConfig.customModelRepoID,
                quantization: effectiveQuant,
                displayName: currentModelDisplayName
            )
        }
        return nil
    }

    private func resolvedCurrentModelName(config: ComputeDraftConfig) -> String {
        if let custom = config.customModelRepoID, !custom.isEmpty {
            return viewModel.customModelEntry(repoID: custom, recipe: config.recipe)?.displayName
                ?? ComputeCustomModelEntry.defaultDisplayName(for: custom)
        }
        return viewModel.modelSpec(for: config)?.displayName ?? config.modelID
    }

    private func formattedSummaryName(name: String, recipe: ComputeRecipe, quant: QuantizationPreset) -> String {
        guard recipe == .llm else { return name }
        let quantText = (quant == .auto) ? l10n.computePopQuantAuto : quant.rawValue
        return "\(name) (\(quantText))"
    }

    private static func resolveBadge(
        verdict: ComputeModelSwapVRAMVerdict,
        isCurrentModel: Bool,
        isSameExact: Bool,
        l10n: L10n
    ) -> (text: String, tone: ComputeHotSwapRowItem.BadgeTone, isOverflow: Bool) {
        if isSameExact {
            return (l10n.computeHotSwapCurrentTag, .current, false)
        }
        switch verdict {
        case .sameAsCurrent:
            return (l10n.computeHotSwapCurrentTag, .current, false)
        case .allowed(let estimate):
            if let req = estimate.breakdown?.requiredGB {
                return (String(format: "%.1f GB", req), .neutral, false)
            }
            return (isCurrentModel ? l10n.computeHotSwapCurrentTag : l10n.computeHotSwapBadgeUnknownVRAM, isCurrentModel ? .current : .unknown, false)
        case .allowedWithTightWarning(let estimate):
            let req = estimate.breakdown.map { String(format: "%.1f", $0.requiredGB) } ?? "?"
            return (l10n.computeHotSwapBadgeTight(gb: req), .tight, false)
        case .vramOverflow(let estimate):
            let req = estimate.breakdown.map { String(format: "%.1f", $0.requiredGB) } ?? "?"
            return (l10n.computeHotSwapBadgeOverflow(gb: req), .overflow, true)
        case .missingHFToken:
            return (l10n.computeHotSwapBadgeNeedsHFToken, .missingToken, false)
        case .requiresUnknownVRAMConfirmation:
            return (l10n.computeHotSwapBadgeUnknownVRAM, .unknown, false)
        case .unsupportedRecipe, .recipeMismatch:
            return ("—", .unknown, true)
        }
    }
}

// MARK: - Single Candidate Row (Pure Value Props, Zero ViewModel Capture)

private struct ComputeHotSwapRowView: View {
    let item: ComputeHotSwapRowItem
    let isDark: Bool
    let accent: Color
    let onSelect: @MainActor @Sendable () -> Void

    @State private var isHovered = false
    @State private var isKeyboardFocused = false
    @FocusState private var isFocused: Bool

    nonisolated init(
        item: ComputeHotSwapRowItem,
        isDark: Bool,
        accent: Color,
        onSelect: @escaping @MainActor @Sendable () -> Void
    ) {
        self.item = item
        self.isDark = isDark
        self.accent = accent
        self.onSelect = onSelect
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        let green = HimalayaColor.statusGreen(isDark)
        let badgeColor: Color = switch item.badgeTone {
        case .current:
            green
        case .neutral:
            HimalayaColor.textSecondary(isDark)
        case .tight:
            HimalayaColor.statusAmber(isDark)
        case .overflow:
            HimalayaColor.statusRed(isDark)
        case .missingToken:
            HimalayaColor.statusAmber(isDark)
        case .unknown:
            HimalayaColor.textTertiary(isDark)
        }

        let bgColor: Color = if item.isSelectedCandidate {
            accent.opacity(isDark ? 0.15 : 0.10)
        } else if isHovered {
            HimalayaColor.hoverNeutral(isDark)
        } else {
            Color.clear
        }

        Button(action: onSelect) {
            HStack(spacing: 8) {
                if item.isCurrentRunning {
                    Circle()
                        .fill(green)
                        .frame(width: 6, height: 6)
                        .accessibilityHidden(true)
                }

                VStack(alignment: .leading, spacing: 1) {
                    Text(item.title)
                        .font(.system(size: 13, weight: (item.isSelectedCandidate || item.isCurrentRunning) ? .semibold : .regular))
                        .foregroundStyle(HimalayaColor.textPrimary(isDark))
                        .lineLimit(1)
                        .truncationMode(.middle)

                    if let subtitle = item.subtitle, !subtitle.isEmpty {
                        Text(subtitle)
                            .font(.system(size: 11))
                            .foregroundStyle(HimalayaColor.textTertiary(isDark))
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }

                Spacer(minLength: 8)

                Text(item.badgeText)
                    .font(.system(size: 11.5, weight: (item.badgeTone == .current || item.badgeTone == .overflow || item.badgeTone == .tight || item.badgeTone == .missingToken) ? .semibold : .regular))
                    .monospacedDigit()
                    .foregroundStyle(badgeColor)
                    .lineLimit(1)
                    .fixedSize()
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(bgColor, in: shape)
            .overlay(
                shape.strokeBorder(
                    item.isSelectedCandidate ? accent.opacity(0.32) : Color.clear,
                    lineWidth: 1
                )
            )
            .overlay(
                HimalayaFocusRing(shape: shape, isVisible: isKeyboardFocused)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(HimalayaPressButtonStyle())
        .focusEffectDisabled()
        .focused($isFocused)
        .onChange(of: isFocused) { _, focused in
            isKeyboardFocused = focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()
        }
        .onHover { hovering in
            isHovered = hovering
        }
        .opacity(item.isOverflow ? 0.55 : 1.0)
        .accessibilityLabel("\(item.title), \(item.badgeText)")
    }
}
