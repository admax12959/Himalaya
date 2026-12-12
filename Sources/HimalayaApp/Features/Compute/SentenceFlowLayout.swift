import HimalayaCore
import HimalayaDesign
import SwiftUI

// MARK: - Kinsoku Punctuation Gluing Layout Value Key

public struct SentenceFlowGlueToPreviousKey: LayoutValueKey {
    public static let defaultValue: Bool = false
}

public extension View {
    func sentenceFlowGlueToPrevious(_ glued: Bool = true) -> some View {
        layoutValue(key: SentenceFlowGlueToPreviousKey.self, value: glued)
    }
}

// MARK: - Native Nonisolated Flow Layout (DisplayLink-Safe, Cached Row Layout + CJK Kinsoku Gluing — P10)

public struct SentenceFlowLayout: Layout, Sendable {
    public let horizontalSpacing: CGFloat
    public let lineSpacing: CGFloat

    fileprivate struct RowItem: Sendable {
        let index: Int
        let size: CGSize
        let gluesToPrevious: Bool
    }
    fileprivate struct Row: Sendable { var items: [RowItem] = []; var width: CGFloat = 0; var height: CGFloat = 0 }

    public struct Cache: Sendable {
        var intrinsicSizes: [CGSize] = []
        var gluedFlags: [Bool] = []
        var lastMaxWidth: CGFloat?
        fileprivate var cachedRows: [Row] = []
    }

    public nonisolated init(horizontalSpacing: CGFloat = 2, lineSpacing: CGFloat = 10) {
        self.horizontalSpacing = horizontalSpacing
        self.lineSpacing = lineSpacing
    }

    public nonisolated func makeCache(subviews: Subviews) -> Cache {
        Cache(
            intrinsicSizes: measureIntrinsicSizes(subviews: subviews),
            gluedFlags: readGluedFlags(subviews: subviews)
        )
    }

    public nonisolated func updateCache(_ cache: inout Cache, subviews: Subviews) {
        cache.intrinsicSizes = measureIntrinsicSizes(subviews: subviews)
        cache.gluedFlags = readGluedFlags(subviews: subviews)
        cache.lastMaxWidth = nil
        cache.cachedRows = []
    }

    public nonisolated func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) -> CGSize {
        let maxWidth: CGFloat = (proposal.width.map { $0.isFinite && $0 > 0 ? $0 : .greatestFiniteMagnitude }) ?? .greatestFiniteMagnitude
        let rows = resolvedRows(maxWidth: maxWidth, subviews: subviews, cache: &cache)
        var totalHeight: CGFloat = 0, widestRow: CGFloat = 0
        for (idx, row) in rows.enumerated() {
            if idx > 0 { totalHeight += lineSpacing }
            totalHeight += row.height
            widestRow = max(widestRow, row.width)
        }
        let resolvedWidth = (proposal.width.map { $0.isFinite && $0 >= 0 ? $0 : widestRow }) ?? widestRow
        return CGSize(width: resolvedWidth.isFinite ? max(0, resolvedWidth) : 0, height: totalHeight.isFinite ? max(0, totalHeight) : 0)
    }

    public nonisolated func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) {
        guard bounds.minX.isFinite, bounds.minY.isFinite, bounds.width.isFinite, bounds.height.isFinite, bounds.width >= 0, bounds.height >= 0 else { return }
        let rows = resolvedRows(maxWidth: bounds.width, subviews: subviews, cache: &cache)
        var cursorY = bounds.minY
        for row in rows {
            var cursorX = bounds.minX
            for (pos, item) in row.items.enumerated() {
                if pos > 0 && !item.gluesToPrevious {
                    cursorX += horizontalSpacing
                }
                let w = min(item.size.width, bounds.width), h = item.size.height
                let y = cursorY + floor(max(0, row.height - h) * 0.5)
                guard cursorX.isFinite, y.isFinite, w.isFinite, h.isFinite, w >= 0, h >= 0 else { continue }
                subviews[item.index].place(at: CGPoint(x: cursorX, y: y), anchor: .topLeading, proposal: ProposedViewSize(width: w, height: h))
                cursorX += w
            }
            cursorY += row.height + lineSpacing
        }
    }

    private nonisolated func resolvedRows(maxWidth: CGFloat, subviews: Subviews, cache: inout Cache) -> [Row] {
        if cache.intrinsicSizes.count != subviews.count || cache.gluedFlags.count != subviews.count {
            cache.intrinsicSizes = measureIntrinsicSizes(subviews: subviews)
            cache.gluedFlags = readGluedFlags(subviews: subviews)
            cache.lastMaxWidth = nil
        }
        if let last = cache.lastMaxWidth, last == maxWidth {
            return cache.cachedRows
        }
        let rows = Self.computeRows(
            maxWidth: maxWidth,
            horizontalSpacing: horizontalSpacing,
            intrinsicSizes: cache.intrinsicSizes,
            gluedFlags: cache.gluedFlags
        )
        cache.lastMaxWidth = maxWidth
        cache.cachedRows = rows
        return rows
    }

    private nonisolated func measureIntrinsicSizes(subviews: Subviews) -> [CGSize] {
        subviews.map { Self.sanitizeSize($0.sizeThatFits(.unspecified)) }
    }

    private nonisolated func readGluedFlags(subviews: Subviews) -> [Bool] {
        subviews.map { $0[SentenceFlowGlueToPreviousKey.self] }
    }

    private nonisolated static func sanitizeSize(_ raw: CGSize) -> CGSize {
        CGSize(width: (raw.width.isFinite && raw.width > 0) ? raw.width : 0, height: (raw.height.isFinite && raw.height > 0) ? raw.height : 0)
    }

    /// Pure, deterministic row-wrapping index projection used by tests and layout (enforces CJK kinsoku punctuation gluing).
    public nonisolated static func computeRowIndices(
        maxWidth: CGFloat,
        horizontalSpacing: CGFloat,
        items: [(size: CGSize, gluesToPrevious: Bool)]
    ) -> [[Int]] {
        let rows = computeRows(
            maxWidth: maxWidth,
            horizontalSpacing: horizontalSpacing,
            intrinsicSizes: items.map(\.size),
            gluedFlags: items.map(\.gluesToPrevious)
        )
        return rows.map { $0.items.map(\.index) }
    }

    /// Splits leading line-start-prohibited kinsoku punctuation (`，`, `。`, `,`, `.`, `、`, `：`, `；`) from connector text
    /// so punctuation glues atomically to its previous sibling while subsequent words wrap cleanly.
    public nonisolated static func splitLeadingKinsokuPunctuation(_ text: String) -> (gluedPunctuation: String?, remainder: String?) {
        guard !text.isEmpty else { return (nil, nil) }
        let kinsokuLeading: Set<Character> = ["，", "。", ",", ".", "、", "：", "；", ":", ";"]
        var index = text.startIndex
        while index < text.endIndex && kinsokuLeading.contains(text[index]) {
            index = text.index(after: index)
        }
        guard index > text.startIndex else {
            return (nil, text)
        }
        // Keep a single trailing space attached to ASCII punctuation (e.g., ", ") when followed by more words.
        var splitIndex = index
        if splitIndex < text.endIndex && text[splitIndex] == " " {
            splitIndex = text.index(after: splitIndex)
        }
        let punct = String(text[..<splitIndex])
        let rest = String(text[splitIndex...])
        return (punct, rest.isEmpty ? nil : rest)
    }

    private nonisolated static func computeRows(
        maxWidth: CGFloat,
        horizontalSpacing: CGFloat,
        intrinsicSizes: [CGSize],
        gluedFlags: [Bool]
    ) -> [Row] {
        guard !intrinsicSizes.isEmpty else { return [] }
        let hasLimit = maxWidth.isFinite && maxWidth > 0 && maxWidth < .greatestFiniteMagnitude
        let limit = hasLimit ? maxWidth : CGFloat.greatestFiniteMagnitude

        // Partition items into indivisible atomic clusters so glued punctuation wraps together with its predecessor.
        var groups: [[RowItem]] = []
        for (index, rawSize) in intrinsicSizes.enumerated() {
            let clean = sanitizeSize(rawSize)
            let size = CGSize(width: hasLimit ? min(clean.width, limit) : clean.width, height: clean.height)
            let glued = (index > 0) && (index < gluedFlags.count ? gluedFlags[index] : false)
            let item = RowItem(index: index, size: size, gluesToPrevious: glued)
            if glued, !groups.isEmpty {
                groups[groups.count - 1].append(item)
            } else {
                groups.append([item])
            }
        }

        var rows: [Row] = []
        var current = Row()
        for group in groups {
            var groupWidth: CGFloat = 0
            var groupHeight: CGFloat = 0
            for (pos, item) in group.enumerated() {
                if pos > 0 && !item.gluesToPrevious {
                    groupWidth += horizontalSpacing
                }
                groupWidth += item.size.width
                groupHeight = max(groupHeight, item.size.height)
            }
            let proposedWidth = current.items.isEmpty ? groupWidth : current.width + horizontalSpacing + groupWidth
            if !current.items.isEmpty && proposedWidth > limit {
                rows.append(current)
                current = Row(items: group, width: groupWidth, height: groupHeight)
            } else {
                current.items.append(contentsOf: group)
                current.width = proposedWidth
                current.height = max(current.height, groupHeight)
            }
        }
        if !current.items.isEmpty { rows.append(current) }
        return rows
    }
}

// MARK: - Sentence Rendering Mode & Step Progress State

public enum ComputeSentenceRenderMode: Equatable, Sendable {
    case editable, progress(activeStep: ComputeSentenceStep), receipt
}

public enum ComputeSentenceStep: Int, Equatable, Sendable, CaseIterable { case gpu = 0, drive = 1, model = 2, port = 3 }

public enum ComputeTokenProgressVisual: Equatable, Sendable {
    case editable, pending, active(isWarning: Bool), done, skipped, receipt, hotSwappable, hotSwapping, hotSwapConfirmed
}

// MARK: - V9 Single-Sentence Composer (Editable / Progress / Receipt)

struct ComputeSentenceComposerView: View {
    @Bindable var viewModel: ComputeViewModel
    let l10n: L10n
    let mode: ComputeSentenceRenderMode
    let isCompact: Bool
    var precomputedEstimate: ComputeVRAMEstimate? = nil

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let isDark = colorScheme == .dark
        let config = (mode == .editable) ? viewModel.draftConfig : viewModel.effectiveExecutionConfig
        let isReceipt = (mode == .receipt)
        let fontSize: CGFloat = isReceipt ? 15 : (isCompact ? 18 : 20)
        let lineSpacing: CGFloat = isReceipt ? 4 : (isCompact ? 8 : 10)
        let connectorColor = HimalayaColor.textSecondary(isDark)
        let isFlashActive = viewModel.activeHitstopPhase.isPresetFlashActive

        let isHotSwappableReceipt = isReceipt && viewModel.canHotSwapModelInCurrentState
        let modelToken: ComputePopoverToken = isHotSwappableReceipt ? .hotSwapModel : .model
        let modelVisual = resolvedModelTokenVisual(isHotSwappableReceipt: isHotSwappableReceipt)
        let modelTitle = resolvedModelDisplayTitle(config: config, isHotSwappableReceipt: isHotSwappableReceipt)
        let modelHelp = isHotSwappableReceipt ? l10n.computeHotSwapHelpText : modelHelpText(config: config)
        let shutdownLabel = resolvedShutdownLabel(config: config)
        let showAccountToken = viewModel.accounts.count >= 2
        let slotAccount = showAccountToken ? viewModel.accountSummary(for: viewModel.selectedSlotID) : nil
        let slotAccountBadge = showAccountToken ? (viewModel.accountBadge(for: slotAccount?.id) ?? "?") : nil
        let isSlotAccountExpired = (slotAccount?.isExpired == true)
        let slotAccountBalanceCU = isSlotAccountExpired
            ? nil
            : slotAccount.flatMap { viewModel.usageSnapshot(for: $0.id)?.balanceCU ?? $0.lastKnownBalanceCU }
        let isPortInvalid = !config.isPortValid || (mode == .editable && viewModel.slotPortValidationError(for: viewModel.selectedSlotID) != nil)
        let portAutoAdjustedFrom = (mode == .editable) ? viewModel.selectedSlot.portAutoAdjustedFrom : nil

        VStack(alignment: .leading, spacing: 6) {
            SentenceFlowLayout(horizontalSpacing: isReceipt ? 1 : 2, lineSpacing: lineSpacing) {
                connectorText(l10n.computeSentenceUse, size: fontSize, color: connectorColor)
                if showAccountToken, let badge = slotAccountBadge {
                    let badgeShort = l10n.computeAccountBadgeShort(badge)
                    let editableTitle: String = if isSlotAccountExpired {
                        "\(badgeShort) · \(l10n.computeBalanceExpired)"
                    } else if let cu = slotAccountBalanceCU {
                        "\(badgeShort) · \(String(format: "%.1f", cu)) CU"
                    } else {
                        badgeShort
                    }
                    let accountTitle = (mode == .editable) ? editableTitle : badgeShort
                    let accountHelp = slotAccount.map { "\($0.email) · \(l10n.computeHelpAccount)" } ?? l10n.computeHelpAccount
                    ComputeSentenceAccountTokenPill(
                        title: accountTitle,
                        helpText: accountHelp,
                        isEditable: mode == .editable,
                        fontSize: fontSize,
                        isFlashing: isFlashActive,
                        viewModel: viewModel,
                        l10n: l10n
                    )
                    connectorText(l10n.computeSentenceAccountConnector, size: fontSize, color: connectorColor)
                }
                pill(.gpu, title: formattedGPULabel(config: config), help: l10n.computeHelpGPU, visual: tokenVisual(for: .gpu, skipped: false), size: fontSize, flashing: isFlashActive)

                if config.effectiveRequire80GB { connectorText(l10n.computeSentenceNo40GB, size: fontSize, color: connectorColor) }
                connectorText(l10n.computeSentenceComma, size: fontSize, color: connectorColor)
                pill(.drive, title: config.mountDrive ? l10n.computeTokenMountDrive : l10n.computeTokenNoDrive, help: l10n.computeHelpDrive, visual: tokenVisual(for: .drive, skipped: !config.mountDrive), size: fontSize, flashing: isFlashActive)

                connectorText(l10n.computeSentenceComma + recipeVerb(for: config.recipe), size: fontSize, color: connectorColor)
                let modelDirectTap: (@MainActor @Sendable () -> Void)? = (config.recipe != .notebook)
                    ? { @MainActor @Sendable [viewModel] in viewModel.openModelBrowser(isHotSwap: isHotSwappableReceipt) }
                    : nil
                pill(
                    modelToken,
                    title: modelTitle,
                    help: modelHelp,
                    visual: modelVisual,
                    size: fontSize,
                    flashing: isFlashActive,
                    onDirectTap: modelDirectTap
                )

                connectorText(l10n.computeSentenceComma + l10n.computeSentenceViaPortPrefix, size: fontSize, color: connectorColor)
                pill(.port, title: l10n.computeTokenLocalPort(config.localPort), help: l10n.computeHelpPort, visual: tokenVisual(for: .port, skipped: false), size: fontSize, invalid: isPortInvalid, flashing: isFlashActive)

                if config.enableCloudflareTunnel {
                    connectorText(l10n.computeTokenPublicLinkAddon(config.cloudflareExposureMinutes), size: fontSize, color: HimalayaColor.textTertiary(isDark))
                }
                connectorText(l10n.computeSentenceViaPortSuffix, size: fontSize, color: connectorColor)

                if !isReceipt {
                    if config.idleShutdownMinutes <= 0 {
                        pill(.idleTimeout, title: l10n.computeTokenIdleNever, help: l10n.computeHelpIdle, visual: mode == .editable ? .editable : .pending, size: fontSize, flashing: isFlashActive)
                        connectorText(l10n.computeSentenceIdleNeverMid, size: fontSize, color: connectorColor)
                    } else {
                        connectorText(l10n.computeSentenceIdlePrefix, size: fontSize, color: connectorColor)
                        pill(.idleTimeout, title: l10n.computeTokenIdleMinutes(config.idleShutdownMinutes), help: l10n.computeHelpIdle, visual: mode == .editable ? .editable : .pending, size: fontSize, flashing: isFlashActive)
                        connectorText(l10n.computeSentenceIdleMid, size: fontSize, color: connectorColor)
                    }

                    if config.mountDrive {
                        pill(.shutdownAction, title: shutdownLabel, help: l10n.computeHelpShutdown, visual: mode == .editable ? .editable : .pending, size: fontSize, flashing: isFlashActive)
                    } else {
                        Text(shutdownLabel).font(.system(size: fontSize, weight: .semibold))
                            .foregroundStyle(mode == .editable ? HimalayaColor.textPrimary(isDark) : HimalayaColor.textTertiary(isDark)).fixedSize()
                    }
                    connectorText(l10n.computeSentencePeriod, size: fontSize, color: connectorColor)
                }
            }
            if let adjustedFrom = portAutoAdjustedFrom, adjustedFrom != config.localPort {
                Text(l10n.computeSlotPortAutoAdjustedHint(port: config.localPort, from: adjustedFrom))
                    .font(.system(size: 11.5))
                    .monospacedDigit()
                    .foregroundStyle(HimalayaColor.textTertiary(isDark))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .animation(HimalayaMotion.standard(reduceMotion: reduceMotion), value: mode)
    }

    private func pill(_ token: ComputePopoverToken, title: String, help: String, visual: ComputeTokenProgressVisual, size: CGFloat, invalid: Bool = false, flashing: Bool, onDirectTap: (@MainActor @Sendable () -> Void)? = nil) -> some View {
        ComputeSentenceTokenPill(token: token, title: title, helpText: help, visual: visual, fontSize: size, isInvalid: invalid, isFlashing: flashing, viewModel: viewModel, l10n: l10n, onDirectTap: onDirectTap)
    }

    @ViewBuilder
    private func connectorText(_ text: String, size: CGFloat, color: Color) -> some View {
        let parts = SentenceFlowLayout.splitLeadingKinsokuPunctuation(text)
        if let punct = parts.gluedPunctuation {
            Text(punct)
                .font(.system(size: size, weight: .regular))
                .foregroundStyle(color)
                .fixedSize()
                .sentenceFlowGlueToPrevious(true)
        }
        if let remainder = parts.remainder {
            Text(remainder)
                .font(.system(size: size, weight: .regular))
                .foregroundStyle(color)
                .fixedSize()
        }
    }

    private func tokenVisual(for step: ComputeSentenceStep, skipped: Bool) -> ComputeTokenProgressVisual {
        switch mode {
        case .editable: return .editable
        case .receipt: return .receipt
        case .progress(let activeStep):
            if skipped && step == .drive { return .skipped }
            if step.rawValue < activeStep.rawValue { return .done }
            if step == activeStep { return .active(isWarning: step == .drive && viewModel.driveConsentMachine.isInFlight) }
            return .pending
        }
    }

    private func formattedGPULabel(config: ComputeDraftConfig) -> String {
        let gpu = viewModel.activeAllocationAccelerator ?? config.accelerator
        let vram = Int(((viewModel.activeMeasuredVRAMGB.flatMap { $0 > 0 ? $0 : nil }) ?? gpu.nominalVRAMGB).rounded())
        return "\(gpu.cliFlagValue) · \(vram) GB"
    }

    private func resolvedModelTokenVisual(isHotSwappableReceipt: Bool) -> ComputeTokenProgressVisual {
        guard isHotSwappableReceipt else { return tokenVisual(for: .model, skipped: false) }
        switch viewModel.modelSwapMachine.state {
        case .swapping, .canceling, .reconciling: return .hotSwapping
        case .succeeded: return .hotSwapConfirmed
        case .idle, .failed: return .hotSwappable
        }
    }

    private func resolvedModelDisplayTitle(config: ComputeDraftConfig, isHotSwappableReceipt: Bool) -> String {
        if isHotSwappableReceipt, viewModel.modelSwapMachine.isBusy, let target = viewModel.modelSwapMachine.activeTarget {
            return formattedModelLabel(config: target.applying(to: config), allowCachedEstimate: false)
        }
        return formattedModelLabel(config: config, allowCachedEstimate: true)
    }

    private func formattedModelLabel(config: ComputeDraftConfig, allowCachedEstimate: Bool) -> String {
        let name: String = if let custom = config.customModelRepoID, !custom.isEmpty {
            viewModel.customModelEntry(repoID: custom, recipe: config.recipe)?.displayName ?? ComputeCustomModelEntry.defaultDisplayName(for: custom)
        } else if config.modelID == "nb-blank" {
            l10n.computeBlankNotebookName
        } else {
            viewModel.modelSpec(for: config)?.displayName ?? config.modelID
        }
        guard config.recipe == .llm else { return name }
        let quantText: String
        if config.quantization == .auto {
            let estimate = (allowCachedEstimate ? precomputedEstimate : nil)
                ?? ComputeVRAMEstimator.estimate(config: config, model: viewModel.modelSpec(for: config), actualMeasuredVRAMGB: viewModel.activeMeasuredVRAMGB)
            quantText = estimate.breakdown?.selectedQuantization.rawValue ?? l10n.computePopQuantAuto
        } else {
            quantText = config.quantization.rawValue
        }
        return "\(name) · \(quantText)"
    }

    private func modelHelpText(config: ComputeDraftConfig) -> String {
        if let custom = config.customModelRepoID, !custom.isEmpty { return "\(custom) · \(l10n.computeHelpModel)" }
        return l10n.computeHelpModel
    }

    private func recipeVerb(for recipe: ComputeRecipe) -> String {
        switch recipe {
        case .llm: return l10n.computeSentenceRunLLM
        case .comfyui: return l10n.computeSentenceOpenComfy
        case .notebook: return l10n.computeSentenceOpenNotebook
        }
    }

    private func resolvedShutdownLabel(config: ComputeDraftConfig) -> String {
        guard config.effectiveSaveBeforeShutdown else { return l10n.computeTokenStopDirect }
        return config.recipe == .comfyui ? l10n.computeTokenSaveWorksAndStop : l10n.computeTokenSaveAndStop
    }
}

// MARK: - Interactive Sentence Token Pill (P2: Isolated Popover Observation via ComputeTokenPopoverTrigger)

private struct ComputeSentenceTokenPill: View {
    let token: ComputePopoverToken
    let title: String
    let helpText: String
    let visual: ComputeTokenProgressVisual
    let fontSize: CGFloat
    let isInvalid: Bool
    let isFlashing: Bool
    @Bindable var viewModel: ComputeViewModel
    let l10n: L10n
    var onDirectTap: (@MainActor @Sendable () -> Void)? = nil

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.himalayaTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let isDark = colorScheme == .dark
        let accent = theme.accent
        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)

        ComputeTokenPopoverTrigger(token: token, arrowEdge: .bottom, viewModel: viewModel, l10n: l10n) { isHovered, isActive, open in
            let tapAction: () -> Void = if let onDirectTap {
                { HimalayaHaptics.tap(); onDirectTap() }
            } else {
                open
            }
            pillContent(isDark: isDark, accent: accent, shape: shape, isHovered: isHovered || isActive, onTap: tapAction)
        }
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: visual)
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: isFlashing)
    }

    @ViewBuilder
    private func pillContent(isDark: Bool, accent: Color, shape: RoundedRectangle, isHovered: Bool, onTap: @escaping () -> Void) -> some View {
        switch visual {
        case .editable:
            let fg = isInvalid ? HimalayaColor.statusRed(isDark) : accent
            let bg = isInvalid
                ? HimalayaColor.statusRed(isDark).opacity(0.12)
                : accent.opacity(isFlashing ? 0.24 : (isHovered ? (isDark ? 0.20 : 0.16) : (isDark ? 0.14 : 0.10)))
            interactiveButton(icon: "chevron.down", iconSize: 9, iconOpacity: isHovered ? 0.90 : 0.42, fg: fg, bg: bg, border: nil, height: 30, hPad: 6, shape: shape, onTap: onTap)

        case .hotSwappable:
            let bg = accent.opacity(isHovered ? (isDark ? 0.20 : 0.15) : (isDark ? 0.13 : 0.09))
            interactiveButton(icon: "arrow.triangle.2.circlepath", iconSize: 10, iconOpacity: isHovered ? 0.95 : 0.68, fg: accent, bg: bg, border: accent.opacity(isHovered ? 0.34 : 0.22), height: 26, hPad: 7, shape: shape, onTap: onTap)

        case .receipt:
            Text(title).font(.system(size: fontSize, weight: .medium)).foregroundStyle(HimalayaColor.textPrimary(isDark))
                .lineLimit(1).truncationMode(.middle).padding(.horizontal, 2)

        case .hotSwapping, .hotSwapConfirmed:
            let isConfirmed = (visual == .hotSwapConfirmed)
            let tint = isConfirmed ? HimalayaColor.statusGreen(isDark) : accent
            HStack(spacing: isConfirmed ? 4 : 5) {
                LeadingIndicatorSlot(idleContent: .none, isLoading: !isConfirmed, isConfirmed: isConfirmed, checkmarkSize: 11, checkmarkColor: HimalayaColor.statusGreen(isDark), spinnerTint: accent)
                Text(title).font(.system(size: fontSize, weight: .semibold)).foregroundStyle(tint).lineLimit(1).truncationMode(.middle)
            }
            .padding(.horizontal, 7).frame(height: 26)
            .background(tint.opacity(isDark ? 0.14 : 0.10), in: shape)
            .overlay(shape.strokeBorder(tint.opacity(isConfirmed ? 0.28 : 0.24), lineWidth: 1).allowsHitTesting(false))
            .help(helpText)

        case .pending, .skipped:
            Text(title).font(.system(size: fontSize, weight: .semibold))
                .foregroundStyle(visual == .skipped ? HimalayaColor.textPrimary(isDark) : HimalayaColor.textTertiary(isDark))
                .lineLimit(1).truncationMode(.middle).padding(.horizontal, 3).frame(height: 28)

        case .done:
            HStack(spacing: 4) {
                LeadingIndicatorSlot(idleContent: .none, isLoading: false, isConfirmed: true, checkmarkSize: 11, checkmarkColor: HimalayaColor.statusGreen(isDark))
                Text(title).font(.system(size: fontSize, weight: .semibold)).foregroundStyle(HimalayaColor.textPrimary(isDark)).lineLimit(1).truncationMode(.middle)
            }
            .padding(.horizontal, 3).frame(height: 28)

        case .active(let isWarning):
            let activeColor = isWarning ? HimalayaColor.statusAmber(isDark) : accent
            HStack(spacing: 4) {
                LeadingIndicatorSlot(idleContent: .none, isLoading: true, isConfirmed: false, checkmarkColor: HimalayaColor.statusGreen(isDark), spinnerTint: activeColor)
                Text(title).font(.system(size: fontSize, weight: .semibold)).foregroundStyle(activeColor).lineLimit(1).truncationMode(.middle)
            }
            .padding(.horizontal, 5).frame(height: 28)
            .background(activeColor.opacity(isDark ? 0.14 : 0.10), in: shape)
        }
    }

    private func interactiveButton(icon: String, iconSize: CGFloat, iconOpacity: Double, fg: Color, bg: Color, border: Color?, height: CGFloat, hPad: CGFloat, shape: RoundedRectangle, onTap: @escaping () -> Void) -> some View {
        Button(action: onTap) {
            HStack(spacing: 4) {
                Text(title).font(.system(size: fontSize, weight: .semibold)).foregroundStyle(fg).lineLimit(1).truncationMode(.middle)
                HimalayaIcon(icon, size: iconSize).foregroundStyle(fg.opacity(iconOpacity)).accessibilityHidden(true)
            }
            .padding(.horizontal, hPad).frame(height: height)
            .background(bg, in: shape)
            .overlay(shape.strokeBorder(border ?? .clear, lineWidth: border == nil ? 0 : 1).allowsHitTesting(false))
            .contentShape(Rectangle())
        }
        .buttonStyle(HimalayaPressButtonStyle())
        .himalayaKeyboardFocusRing(shape: shape)
        .help(helpText)
        .accessibilityLabel("\(title), \(helpText)")
    }
}

// MARK: - Per-Slot Google Account Inline Token Pill

private struct ComputeSentenceAccountTokenPill: View {
    let title: String
    let helpText: String
    let isEditable: Bool
    let fontSize: CGFloat
    let isFlashing: Bool
    @Bindable var viewModel: ComputeViewModel
    let l10n: L10n

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.himalayaTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let isDark = colorScheme == .dark
        let accent = theme.accent
        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)

        if isEditable {
            ComputeTokenPopoverTrigger(token: .account, arrowEdge: .bottom, viewModel: viewModel, l10n: l10n) { hovered, isPopoverActive, open in
                let active = hovered || isPopoverActive
                let bg = accent.opacity(isFlashing ? 0.24 : (active ? (isDark ? 0.20 : 0.16) : (isDark ? 0.14 : 0.10)))
                Button(action: open) {
                    HStack(spacing: 4) {
                        Text(title)
                            .font(.system(size: fontSize, weight: .semibold))
                            .monospacedDigit()
                            .foregroundStyle(accent)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        HimalayaIcon("chevron.down", size: 9)
                            .foregroundStyle(accent.opacity(active ? 0.90 : 0.42))
                            .accessibilityHidden(true)
                    }
                    .padding(.horizontal, 6)
                    .frame(height: 30)
                    .background(bg, in: shape)
                    .contentShape(Rectangle())
                }
                .buttonStyle(HimalayaPressButtonStyle())
                .himalayaKeyboardFocusRing(shape: shape)
                .help(helpText)
                .accessibilityLabel("\(title), \(helpText)")
                .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: active)
            }
        } else {
            Text(title)
                .font(.system(size: fontSize, weight: .medium))
                .foregroundStyle(HimalayaColor.textPrimary(isDark))
                .lineLimit(1)
                .truncationMode(.middle)
                .padding(.horizontal, 2)
                .help(helpText)
        }
    }
}
