import Foundation
import HimalayaCore
import HimalayaDesign
import SwiftUI

/// Session detail inspector built strictly on `HimalayaSheetChrome(.editor)` (`600pt`, #4 §4.4).
/// Displays: (a) 2×3 FinOps ledger + metadata line, (b) 180pt interactive linear Context Growth chart
/// driven by `UsageScatterInteractionMachine` (main steps connected, subagent steps unconnected neutral dots,
/// 200K red dashed line when max ≥ 150K, live step readout & tap-to-copy), and (c) full precomputed subagent list.
internal struct UsageSessionDetailSheet: View {
    let session: UsageSessionTreeSummary
    let hasPricedData: Bool
    let hasConversationMetadata: Bool
    let l10n: L10n
    let onCopySessionID: @MainActor (String) -> Void
    let onCopySummary: @MainActor (UsageSessionTreeSummary) -> Void
    let onCopyStepSummary: @MainActor (UsageSessionStepPoint) -> Void
    let onClose: @MainActor () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.himalayaTheme) private var theme
    @State private var copyConfirmState: CopyConfirmState = .idle
    @State private var copyGeneration: UInt64 = 0
    @State private var copyConfirmTask: Task<Void, Never>?

    private enum CopyConfirmKind: Equatable {
        case sessionID
        case summary
    }

    private enum CopyConfirmState: Equatable {
        case idle
        case confirmed(kind: CopyConfirmKind, generation: UInt64)
    }

    private func isConfirmed(_ kind: CopyConfirmKind) -> Bool {
        if case .confirmed(let activeKind, _) = copyConfirmState {
            return activeKind == kind
        }
        return false
    }

    var body: some View {
        let isDark = colorScheme == .dark
        let subagentRows = UsageViewModel.buildSubagentRowSnapshots(
            from: session,
            hasPricedData: hasPricedData,
            limit: nil
        )

        HimalayaSheetChrome(
            title: session.title,
            systemImage: "point.3.filled.connected.trianglepath.dotted",
            iconTone: .accent,
            size: .editor,
            cancelTitle: l10n.close,
            closeHelpText: l10n.close,
            onClose: onClose
        ) {
            HStack(spacing: 8) {
                HimalayaSecondaryButton(
                    l10n.usageSessionSheetCopyID,
                    systemImage: "doc.on.doc",
                    isConfirmed: isConfirmed(.sessionID)
                ) {
                    triggerCopy(.sessionID)
                }

                HimalayaSecondaryButton(
                    l10n.usageSessionSheetCopySummary,
                    systemImage: "text.alignleft",
                    isConfirmed: isConfirmed(.summary)
                ) {
                    triggerCopy(.summary)
                }
            }
        } primaryFooter: {
            EmptyView()
        } content: {
            VStack(alignment: .leading, spacing: 20) {
                ledgerSection(isDark: isDark)
                contextGrowthSection(isDark: isDark)
                if !subagentRows.isEmpty {
                    subagentsSection(rows: subagentRows, isDark: isDark)
                }
            }
        }
        .onDisappear {
            copyConfirmTask?.cancel()
            copyConfirmTask = nil
        }
    }

    private func triggerCopy(_ kind: CopyConfirmKind) {
        switch kind {
        case .sessionID:
            onCopySessionID(session.rootConversationID)
        case .summary:
            onCopySummary(session)
        }
        copyConfirmTask?.cancel()
        copyGeneration &+= 1
        let gen = copyGeneration
        copyConfirmState = .confirmed(kind: kind, generation: gen)
        copyConfirmTask = Task { @MainActor in
            do {
                try await Task.sleep(for: .milliseconds(1_200))
            } catch {
                return
            }
            if case .confirmed(_, let active) = copyConfirmState, active == gen {
                copyConfirmState = .idle
            }
        }
    }

    // MARK: - (a) 2×3 Ledger + Metadata Line

    private func ledgerSection(isDark: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        let totalCostText = hasPricedData ? UsageViewModel.formatCostUSD(session.totalCostUSD) : "—"
        let rootCostText = hasPricedData ? UsageViewModel.formatCostUSD(session.rootCostUSD) : "—"
        let subCostText: String = {
            guard hasConversationMetadata, session.subagentCount > 0 else { return "—" }
            guard hasPricedData else { return "—" }
            let pct = UsageViewModel.formatWholePercent(session.subagentCostShare)
            return "\(UsageViewModel.formatCostUSD(session.subagentCostUSD)) (\(pct))"
        }()
        let ampText: String = {
            guard hasConversationMetadata, session.subagentCount > 0 else { return "—" }
            return UsageViewModel.formatAmplification(session.subagentAmplificationRatio)
        }()
        let reqText = UsageViewModel.formatExactInteger(Int64(session.requestCount))
        let cacheText = UsageViewModel.formatCCSwitchHitRate(session.cacheHitRate)

        let workspaceLabel = session.workspacePath ?? l10n.usageWorkspaceUnassigned
        let clientLabel = l10n.usageClientSurfaceLabel(session.clientSurface)
        let metaLine = "\(workspaceLabel) · \(session.primaryModelName) · \(clientLabel)"

        return VStack(alignment: .leading, spacing: 8) {
            VStack(spacing: 0) {
                HStack(spacing: 0) {
                    ledgerCell(label: l10n.usageSessionSheetTotalCost, value: totalCostText, isDark: isDark)
                    verticalHairline(isDark: isDark)
                    ledgerCell(label: l10n.usageSessionSheetRootCost, value: rootCostText, isDark: isDark)
                    verticalHairline(isDark: isDark)
                    ledgerCell(label: l10n.usageSessionSheetSubagentCost, value: subCostText, isDark: isDark)
                }

                Rectangle()
                    .fill(HimalayaColor.borderSubtle(isDark))
                    .frame(height: 1)

                HStack(spacing: 0) {
                    ledgerCell(label: l10n.usageSessionSheetAmplification, value: ampText, isDark: isDark)
                    verticalHairline(isDark: isDark)
                    ledgerCell(label: l10n.usageSessionSheetRequests, value: reqText, isDark: isDark)
                    verticalHairline(isDark: isDark)
                    ledgerCell(label: l10n.usageSessionSheetCacheHit, value: cacheText, isDark: isDark)
                }
            }
            .background(HimalayaColor.cardSurface(isDark), in: shape)
            .overlay(
                shape.strokeBorder(HimalayaColor.borderSubtle(isDark), lineWidth: 1)
            )

            Text(verbatim: metaLine)
                .font(.system(size: 11, weight: .regular))
                .foregroundStyle(HimalayaColor.textTertiary(isDark))
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
                .padding(.horizontal, 4)
        }
    }

    private func ledgerCell(label: String, value: String, isDark: Bool) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(HimalayaColor.textSecondary(isDark))
                .lineLimit(1)
            Text(verbatim: value)
                .font(.system(size: 15, weight: .semibold))
                .monospacedDigit()
                .foregroundStyle(
                    value == "—"
                        ? HimalayaColor.textTertiary(isDark)
                        : HimalayaColor.textPrimary(isDark)
                )
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .textSelection(.enabled)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func verticalHairline(isDark: Bool) -> some View {
        Rectangle()
            .fill(HimalayaColor.borderSubtle(isDark))
            .frame(width: 1, height: 42)
    }

    // MARK: - (b) 180pt Linear Context Growth Chart

    private func contextGrowthSection(isDark: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        return VStack(alignment: .leading, spacing: 6) {
            Text(l10n.usageSessionSheetContextGrowthTitle)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(HimalayaColor.textSecondary(isDark))
                .padding(.horizontal, 4)

            UsageSessionContextGrowthChartView(
                steps: session.stepTrajectory,
                maxPromptTokens: session.maxPromptTokens,
                longContextRequestCount: session.longContextRequestCount,
                firstLongContextStepIndex: session.firstLongContextStepIndex,
                hasPricedData: hasPricedData,
                l10n: l10n,
                isDark: isDark,
                accent: theme.accent,
                onCopyStepSummary: onCopyStepSummary
            )
            .padding(12)
            .background(HimalayaColor.cardSurface(isDark), in: shape)
            .overlay(
                shape.strokeBorder(HimalayaColor.borderSubtle(isDark), lineWidth: 1)
            )
        }
    }

    // MARK: - (c) Full Precomputed Subagent List

    private func subagentsSection(rows: [UsageSubagentRowSnapshot], isDark: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)

        return VStack(alignment: .leading, spacing: 6) {
            Text(l10n.usageSessionSheetSubagentsSectionTitle(rows.count))
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(HimalayaColor.textSecondary(isDark))
                .padding(.horizontal, 4)

            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(rows.enumerated()), id: \.element.id) { @Sendable idx, subRow in
                    UsageSubagentRowView(
                        row: subRow,
                        isCompactWidth: false,
                        isDark: isDark,
                        showTopDivider: idx > 0,
                        baseIndent: 4
                    )
                    .equatable()
                }
            }
            .padding(.vertical, 4)
            .background(HimalayaColor.cardSurface(isDark), in: shape)
            .overlay(
                shape.strokeBorder(HimalayaColor.borderSubtle(isDark), lineWidth: 1)
            )
        }
    }
}

// MARK: - 180pt Linear Context Growth Chart (Explicit UsageScatterInteractionMachine FSM)

private struct UsageContextStepPlotPoint: Sendable, Equatable {
    let id: String
    let idx: Int
    let nx: CGFloat
    let ny: CGFloat
    let isSubagent: Bool
    let usedAboveThreshold: Bool
}

private struct UsageSessionContextGrowthChartView: View {
    let steps: [UsageSessionStepPoint]
    let maxPromptTokens: Int64
    let longContextRequestCount: Int
    let firstLongContextStepIndex: Int?
    let hasPricedData: Bool
    let l10n: L10n
    let isDark: Bool
    let accent: Color
    let onCopyStepSummary: @MainActor (UsageSessionStepPoint) -> Void

    @State private var interaction: UsageScatterInteractionMachine = UsageScatterInteractionMachine()
    @State private var graceTimerTask: Task<Void, Never>? = nil

    private static let plotHeight: CGFloat = 180
    private static let yAxisWidth: CGFloat = 44
    private static let inset: CGFloat = 8
    private static let threshold200K: Int64 = 200_000
    private static let showThresholdFloor: Int64 = 150_000

    private var show200KLine: Bool {
        maxPromptTokens >= Self.showThresholdFloor
    }

    private var yMaxTokens: Double {
        let peak = Double(max(maxPromptTokens, 1_000))
        let target = show200KLine ? max(peak * 1.10, 220_000.0) : peak * 1.12
        let magnitude = pow(10.0, floor(log10(max(target, 1.0))))
        let nice = ceil(target / (magnitude * 0.5)) * (magnitude * 0.5)
        return max(nice, 1_000.0)
    }

    private var plotPoints: [UsageContextStepPlotPoint] {
        let count = steps.count
        guard count > 0 else { return [] }
        let maxY = yMaxTokens
        let denom = max(1, count - 1)
        return steps.enumerated().map { idx, step in
            let nx: CGFloat = count == 1 ? 0.5 : CGFloat(idx) / CGFloat(denom)
            let ny = CGFloat(min(max(Double(step.totalPromptTokens) / maxY, 0.0), 1.0))
            return UsageContextStepPlotPoint(
                id: "step-\(idx)",
                idx: idx,
                nx: nx,
                ny: ny,
                isSubagent: step.isSubagent,
                usedAboveThreshold: step.usedAboveThreshold
            )
        }
    }

    private func activeIndex(in points: [UsageContextStepPlotPoint]) -> Int? {
        guard let activeID = interaction.activePointID else { return nil }
        return points.first(where: { $0.id == activeID })?.idx
    }

    var body: some View {
        let points = plotPoints
        let maxY = yMaxTokens
        let thresholdFraction: CGFloat? = show200KLine
            ? CGFloat(min(max(Double(Self.threshold200K) / maxY, 0.0), 1.0))
            : nil
        let mainPoints = points.filter { !$0.isSubagent }
        let subagentPoints = points.filter { $0.isSubagent && !$0.usedAboveThreshold }
        let redPoints = points.filter { $0.usedAboveThreshold }
        let normalMainPoints = mainPoints.filter { !$0.usedAboveThreshold }
        let activeIdx = activeIndex(in: points)
        let activeStep: UsageSessionStepPoint? = activeIdx.flatMap { idx in
            steps.indices.contains(idx) ? steps[idx] : nil
        }

        VStack(alignment: .leading, spacing: 8) {
            // Fixed single-line readout above chart (live hover/selection detail)
            readoutLine(activeStep: activeStep)
                .frame(height: 18, alignment: .leading)

            if steps.isEmpty {
                Text(l10n.usageTrendEmptyLabel)
                    .font(.system(size: 11.5))
                    .foregroundStyle(HimalayaColor.textTertiary(isDark))
                    .frame(maxWidth: .infinity, minHeight: Self.plotHeight)
            } else {
                HStack(alignment: .top, spacing: 8) {
                    VStack(alignment: .trailing, spacing: 0) {
                        Text(verbatim: UsageViewModel.formatCompactTokens(Int64(maxY.rounded())))
                            .font(.system(size: 10))
                            .monospacedDigit()
                            .foregroundStyle(HimalayaColor.textTertiary(isDark))
                        Spacer(minLength: 0)
                        Text(verbatim: UsageViewModel.formatCompactTokens(Int64((maxY * 0.5).rounded())))
                            .font(.system(size: 10))
                            .monospacedDigit()
                            .foregroundStyle(HimalayaColor.textTertiary(isDark))
                        Spacer(minLength: 0)
                        Text(verbatim: "0")
                            .font(.system(size: 10))
                            .monospacedDigit()
                            .foregroundStyle(HimalayaColor.textTertiary(isDark))
                    }
                    .frame(width: Self.yAxisWidth, height: Self.plotHeight, alignment: .trailing)

                    GeometryReader { proxy in
                        let size = proxy.size
                        let plotW = max(1, size.width - Self.inset * 2)
                        let plotH = max(1, size.height - Self.inset * 2)
                        let cardBG = HimalayaColor.cardSurface(isDark)

                        ZStack(alignment: .topLeading) {
                            UsageContextGridShape(inset: Self.inset)
                                .stroke(
                                    HimalayaColor.borderSubtle(isDark).opacity(0.65),
                                    style: StrokeStyle(lineWidth: 1, dash: [3, 3])
                                )

                            if let tf = thresholdFraction {
                                UsageContextThresholdLineShape(fraction: tf, inset: Self.inset)
                                    .stroke(
                                        HimalayaColor.statusRed(isDark).opacity(0.60),
                                        style: StrokeStyle(lineWidth: 1, dash: [4, 3])
                                    )
                                let lineY = round(Self.inset + (1.0 - tf) * plotH)
                                Text(verbatim: "200K")
                                    .font(.system(size: 9.5, weight: .semibold))
                                    .monospacedDigit()
                                    .foregroundStyle(HimalayaColor.statusRed(isDark).opacity(0.85))
                                    .padding(.horizontal, 4)
                                    .background(cardBG.opacity(0.92), in: RoundedRectangle(cornerRadius: 3, style: .continuous))
                                    .position(x: round(max(20, size.width - 20)), y: round(max(10, lineY - 9)))
                                    .allowsHitTesting(false)
                            }

                            // Main session polyline ONLY (isSubagent == false)
                            if mainPoints.count >= 2 {
                                UsageContextPolylineShape(points: mainPoints, inset: Self.inset)
                                    .stroke(
                                        accent,
                                        style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round)
                                    )
                            }

                            // Subagent unconnected 4pt neutral dots
                            if !subagentPoints.isEmpty {
                                UsageContextDotsShape(points: subagentPoints, diameter: 4, inset: Self.inset)
                                    .fill(HimalayaColor.textSecondary(isDark).opacity(isDark ? 0.65 : 0.55))
                            }

                            // Main session normal dots
                            if !normalMainPoints.isEmpty {
                                UsageContextDotsShape(points: normalMainPoints, diameter: 4.5, inset: Self.inset)
                                    .fill(accent)
                            }

                            // >200K over-threshold red dots
                            if !redPoints.isEmpty {
                                UsageContextDotsShape(points: redPoints, diameter: 6, inset: Self.inset)
                                    .fill(HimalayaColor.statusRed(isDark))
                                UsageContextDotsShape(points: redPoints, diameter: 6, inset: Self.inset)
                                    .stroke(cardBG, lineWidth: 1)
                            }

                            // Concentric hover / selection ring
                            if let idx = activeIdx, points.indices.contains(idx) {
                                let pt = points[idx]
                                let cx = round(Self.inset + pt.nx * plotW)
                                let cy = round(Self.inset + (1.0 - pt.ny) * plotH)
                                ZStack {
                                    Circle()
                                        .strokeBorder(cardBG, lineWidth: 1.5)
                                        .frame(width: 9, height: 9)
                                    Circle()
                                        .strokeBorder(accent, lineWidth: 2)
                                        .frame(width: 13, height: 13)
                                }
                                .position(x: cx, y: cy)
                                .allowsHitTesting(false)
                            }
                        }
                        .contentShape(Rectangle())
                        .onContinuousHover { phase in
                            switch phase {
                            case .active(let location):
                                let nearest = nearestStepPoint(to: location, in: size, points: points)
                                applyInteractionEvent(.pointerHovered(nearestID: nearest?.id), points: points)
                            case .ended:
                                applyInteractionEvent(.pointerExited, points: points)
                            }
                        }
                        .gesture(
                            SpatialTapGesture()
                                .onEnded { value in
                                    if let hit = nearestStepPoint(to: value.location, in: size, points: points) {
                                        applyInteractionEvent(.pointTapped(pointID: hit.id), points: points)
                                    }
                                }
                        )
                    }
                    .frame(maxWidth: .infinity)
                    .frame(height: Self.plotHeight)
                }
            }

            Text(verbatim: footerText)
                .font(.system(size: 11, weight: .regular))
                .monospacedDigit()
                .foregroundStyle(
                    longContextRequestCount > 0
                        ? HimalayaColor.statusRed(isDark)
                        : HimalayaColor.textTertiary(isDark)
                )
                .lineLimit(1)
        }
        .onDisappear {
            graceTimerTask?.cancel()
            graceTimerTask = nil
        }
    }

    private var footerText: String {
        if longContextRequestCount > 0 {
            return l10n.usageSessionSheetLongContextFooter(
                count: longContextRequestCount,
                firstStep: firstLongContextStepIndex ?? 1
            )
        }
        if maxPromptTokens > Self.threshold200K {
            return l10n.usageSessionSheetAbove200KFlatRateFooter(
                peak: UsageViewModel.formatCompactTokens(maxPromptTokens)
            )
        }
        return l10n.usageSessionSheetNoLongContextFooter
    }

    @ViewBuilder
    private func readoutLine(activeStep: UsageSessionStepPoint?) -> some View {
        if let step = activeStep {
            let roleLabel = step.isSubagent
                ? "[\(step.agentName ?? l10n.usageSessionSheetSubagentCost)]"
                : l10n.usageSessionSheetMainAgentLabel
            let promptText = UsageViewModel.formatCompactTokens(step.totalPromptTokens)
            let outText = l10n.usageSessionSheetOutputShort(UsageViewModel.formatCompactTokens(step.outputTokens))
            let costText = hasPricedData ? UsageViewModel.formatCostUSD(step.costUSD) : "—"
            let cacheText = l10n.usageScatterCacheShort(UsageViewModel.formatWholePercent(step.cacheHitRate))
            let baseLine = "#\(step.stepIndex) · \(roleLabel) · Prompt \(promptText) · \(outText) · \(costText) · \(cacheText)"

            HStack(spacing: 4) {
                Text(verbatim: baseLine)
                    .font(.system(size: 11, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(HimalayaColor.textPrimary(isDark))
                    .lineLimit(1)
                    .truncationMode(.tail)

                if step.usedAboveThreshold {
                    Text(verbatim: "· >200K")
                        .font(.system(size: 11, weight: .semibold))
                        .monospacedDigit()
                        .foregroundStyle(HimalayaColor.statusRed(isDark))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
            }
        } else {
            Text(l10n.usageSessionSheetContextReadoutIdle)
                .font(.system(size: 11, weight: .regular))
                .foregroundStyle(HimalayaColor.textTertiary(isDark))
                .lineLimit(1)
        }
    }

    private func nearestStepPoint(
        to location: CGPoint,
        in size: CGSize,
        points: [UsageContextStepPlotPoint]
    ) -> UsageContextStepPlotPoint? {
        guard !points.isEmpty, size.width > 1, size.height > 1 else { return nil }
        let plotW = max(1, size.width - Self.inset * 2)
        let plotH = max(1, size.height - Self.inset * 2)
        var best: UsageContextStepPlotPoint? = nil
        var bestDist = CGFloat.greatestFiniteMagnitude
        for pt in points {
            let cx = round(Self.inset + pt.nx * plotW)
            let cy = round(Self.inset + (1.0 - pt.ny) * plotH)
            let dist = hypot(location.x - cx, location.y - cy)
            if dist <= 24 && dist < bestDist {
                bestDist = dist
                best = pt
            }
        }
        return best
    }

    private func applyInteractionEvent(
        _ event: UsageScatterInteractionMachine.Event,
        points: [UsageContextStepPlotPoint]
    ) {
        let effects = interaction.transition(event)
        for effect in effects {
            switch effect {
            case .none:
                break
            case .cancelGraceTimer:
                graceTimerTask?.cancel()
                graceTimerTask = nil
            case .scheduleGraceTimer(let generation):
                graceTimerTask?.cancel()
                graceTimerTask = Task { @MainActor in
                    do {
                        try await Task.sleep(for: .milliseconds(PopoverHoverPhase.hoverCloseGraceMs))
                    } catch {
                        return
                    }
                    guard !Task.isCancelled else { return }
                    applyInteractionEvent(.graceTimerFired(generation: generation), points: points)
                }
            case .openTarget(let pointID):
                if let pt = points.first(where: { $0.id == pointID }),
                   steps.indices.contains(pt.idx) {
                    HimalayaHaptics.tap()
                    onCopyStepSummary(steps[pt.idx])
                }
            }
        }
    }
}

// MARK: - DisplayLink-Safe Nonisolated Context Chart Shapes

private struct UsageContextGridShape: Shape {
    let inset: CGFloat

    nonisolated func path(in rect: CGRect) -> Path {
        var path = Path()
        guard rect.width > 0, rect.height > 0 else { return path }
        let plotH = max(1, rect.height - inset * 2)
        for frac in [CGFloat(0.0), CGFloat(0.5), CGFloat(1.0)] {
            let y = round(rect.minY + inset + frac * plotH) + 0.5
            path.move(to: CGPoint(x: rect.minX, y: y))
            path.addLine(to: CGPoint(x: rect.maxX, y: y))
        }
        return path
    }
}

private struct UsageContextThresholdLineShape: Shape {
    let fraction: CGFloat
    let inset: CGFloat

    nonisolated func path(in rect: CGRect) -> Path {
        var path = Path()
        guard rect.width > 0, rect.height > 0 else { return path }
        let plotH = max(1, rect.height - inset * 2)
        let y = round(rect.minY + inset + (1.0 - fraction) * plotH) + 0.5
        path.move(to: CGPoint(x: rect.minX, y: y))
        path.addLine(to: CGPoint(x: rect.maxX, y: y))
        return path
    }
}

private struct UsageContextPolylineShape: Shape {
    let points: [UsageContextStepPlotPoint]
    let inset: CGFloat

    nonisolated func path(in rect: CGRect) -> Path {
        var path = Path()
        guard points.count >= 2, rect.width > 0, rect.height > 0 else { return path }
        let plotW = max(1, rect.width - inset * 2)
        let plotH = max(1, rect.height - inset * 2)
        for (i, pt) in points.enumerated() {
            let p = CGPoint(
                x: round(rect.minX + inset + pt.nx * plotW),
                y: round(rect.minY + inset + (1.0 - pt.ny) * plotH)
            )
            if i == 0 {
                path.move(to: p)
            } else {
                path.addLine(to: p)
            }
        }
        return path
    }
}

private struct UsageContextDotsShape: Shape {
    let points: [UsageContextStepPlotPoint]
    let diameter: CGFloat
    let inset: CGFloat

    nonisolated func path(in rect: CGRect) -> Path {
        var path = Path()
        guard !points.isEmpty, rect.width > 0, rect.height > 0 else { return path }
        let plotW = max(1, rect.width - inset * 2)
        let plotH = max(1, rect.height - inset * 2)
        let d = round(diameter)
        let r = d * 0.5
        for pt in points {
            let cx = round(rect.minX + inset + pt.nx * plotW)
            let cy = round(rect.minY + inset + (1.0 - pt.ny) * plotH)
            path.addEllipse(in: CGRect(x: cx - r, y: cy - r, width: d, height: d))
        }
        return path
    }
}
