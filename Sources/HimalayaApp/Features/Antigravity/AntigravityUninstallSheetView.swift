import Foundation
import HimalayaCore
import HimalayaDesign
import HimalayaInfra
import SwiftUI

struct AntigravityUninstallSheetView: View {
    @Bindable var viewModel: AntigravityViewModel
    let l10n: L10n

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let isDark = colorScheme == .dark
        let mode = viewModel.uninstallSheetMode ?? .standard

        VStack(alignment: .leading, spacing: 0) {
            sheetHeader(mode: mode, isDark: isDark)

            Rectangle()
                .fill(HimalayaColor.borderSubtle(isDark))
                .frame(height: 1)

            if viewModel.isScanningUninstallInventory {
                scanningBody(isDark: isDark)
            } else {
                switch mode {
                case .standard:
                    standardConfirmBody(isDark: isDark)
                case .force:
                    forceConfirmBody(isDark: isDark)
                }
            }

            Rectangle()
                .fill(HimalayaColor.borderSubtle(isDark))
                .frame(height: 1)

            sheetFooter(mode: mode, isDark: isDark)
        }
        .frame(width: 520)
        .frame(minHeight: mode == .force ? 320 : 440, maxHeight: 560)
        .background(HimalayaColor.canvas(isDark))
    }

    // MARK: - Header

    private func sheetHeader(mode: RuntimeUninstallMode, isDark: Bool) -> some View {
        let title = mode == .force ? l10n.forceUninstallSheetTitle : l10n.uninstallSheetTitle
        let iconName = mode == .force ? "bolt.slash.fill" : "trash"
        let iconColor = mode == .force ? HimalayaColor.statusRed(isDark) : HimalayaColor.textSecondary(isDark)
        let selectedBytes: UInt64 = {
            guard let inventory = viewModel.uninstallInventory else { return 0 }
            let sel: RuntimeUninstallSelection = mode == .force ? .forceAll : viewModel.uninstallSelection
            return inventory.totalSizeBytes(for: sel)
        }()

        return HStack(spacing: 10) {
            HimalayaIcon(iconName, size: 15)
                .foregroundStyle(iconColor)
                .frame(width: 28, height: 28)
                .background(
                    (mode == .force ? HimalayaColor.statusRed(isDark).opacity(isDark ? 0.16 : 0.10) : HimalayaColor.segmentedTrack(isDark)),
                    in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                )

            Text(title)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(HimalayaColor.textPrimary(isDark))
                .lineLimit(1)

            Spacer(minLength: 8)

            if !viewModel.isScanningUninstallInventory && selectedBytes > 0 {
                Text(verbatim: Self.formatBytes(selectedBytes))
                    .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(mode == .force ? HimalayaColor.statusRed(isDark) : HimalayaColor.textSecondary(isDark))
                    .padding(.horizontal, 9)
                    .frame(height: HimalayaControlHeight.badge)
                    .background(HimalayaColor.segmentedTrack(isDark), in: Capsule(style: .circular))
            }

            HimalayaIconButton(
                systemImage: "xmark",
                helpText: l10n.dismiss
            ) {
                viewModel.cancelUninstallFlow()
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
    }

    // MARK: - Scanning State

    private func scanningBody(isDark: Bool) -> some View {
        UninstallScanningSpinnerView(label: l10n.uninstallScanningLabel, isDark: isDark)
    }

    // MARK: - Standard Interactive Inventory Confirmation

    private func standardConfirmBody(isDark: Bool) -> some View {
        let inventory = viewModel.uninstallInventory
        let runningProcesses = inventory?.runningProcesses ?? []
        let bundleExists = inventory?.runtimeGroupExists ?? false
        let stateExists = inventory?.stateGroupExists ?? false
        let bundleBytes = inventory?.runtimeGroupSizeBytes ?? 0
        let stateBytes = inventory?.stateGroupSizeBytes ?? 0
        let stagingCount = inventory?.stagingItems.count ?? 0
        let stateCount = inventory?.existingStateFileCount ?? 0

        let bundleMeta: String = {
            if !bundleExists {
                return l10n.uninstallNothingToRemove
            }
            if stagingCount > 0 {
                return "\(Self.formatBytes(bundleBytes)) · +\(stagingCount) staging"
            }
            return Self.formatBytes(bundleBytes)
        }()

        let stateMeta: String = {
            if !stateExists {
                return l10n.uninstallNothingToRemove
            }
            return "\(stateCount) · \(Self.formatBytes(stateBytes))"
        }()

        return HimalayaScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if !runningProcesses.isEmpty {
                    runningProcessesBanner(processes: runningProcesses, isDark: isDark)
                }

                VStack(alignment: .leading, spacing: 0) {
                    HimalayaSectionHeader(index: "01", title: l10n.uninstallSectionRemove)
                    ConcentricCard {
                        UninstallSelectableRow(
                            title: l10n.uninstallGroupBundleTitle,
                            pathText: viewModel.runtimeCopyPath,
                            metaText: bundleMeta,
                            isAvailable: bundleExists || !runningProcesses.isEmpty,
                            isSelected: $viewModel.removeRuntimeBundleSelected
                        )

                        HimalayaRowDivider()

                        UninstallSelectableRow(
                            title: l10n.uninstallGroupStateTitle,
                            pathText: "proxy.env · telemetry.token · hm-t.sock · gate-last-error.json",
                            metaText: stateMeta,
                            isAvailable: stateExists,
                            isSelected: $viewModel.removeRuntimeStateSelected
                        )
                    }
                }

                protectedBoundaryCard(isDark: isDark)
            }
            .padding(20)
        }
    }

    // MARK: - Force Uninstall Confirmation

    private func forceConfirmBody(isDark: Bool) -> some View {
        let inventory = viewModel.uninstallInventory
        let runningProcesses = inventory?.runningProcesses ?? []

        return HimalayaScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if !runningProcesses.isEmpty {
                    runningProcessesBanner(processes: runningProcesses, isDark: isDark)
                }

                ConcentricCard {
                    ForceActionPointRow(
                        systemImage: "bolt.fill",
                        tint: HimalayaColor.statusRed(isDark),
                        text: l10n.forceUninstallActionKill,
                        isDark: isDark
                    )

                    HimalayaRowDivider()

                    ForceActionPointRow(
                        systemImage: "trash.fill",
                        tint: HimalayaColor.statusRed(isDark),
                        text: l10n.forceUninstallActionPurge,
                        isDark: isDark
                    )

                    HimalayaRowDivider()

                    ForceActionPointRow(
                        systemImage: "checkmark.shield.fill",
                        tint: HimalayaColor.statusGreen(isDark),
                        text: l10n.forceUninstallActionProtected,
                        isDark: isDark
                    )
                }
            }
            .padding(20)
        }
    }

    // MARK: - Shared Sections

    private func runningProcessesBanner(processes: [RuntimeProcessHandle], isDark: Bool) -> some View {
        let pids = processes.map { "PID \($0.pid)" }.joined(separator: ", ")
        let shape = RoundedRectangle(cornerRadius: HimalayaRadius.cardInner, style: .continuous)
        let amber = HimalayaColor.statusAmber(isDark)

        return HStack(spacing: 8) {
            Circle()
                .fill(amber)
                .frame(width: 7, height: 7)

            Text(l10n.uninstallRunningWarningPrefix)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(HimalayaColor.textPrimary(isDark))
                .lineLimit(1)

            Spacer(minLength: 8)

            Text(verbatim: pids)
                .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(amber)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(amber.opacity(isDark ? 0.14 : 0.10), in: shape)
        .overlay(shape.strokeBorder(amber.opacity(0.32), lineWidth: 1))
    }

    private func protectedBoundaryCard(isDark: Bool) -> some View {
        let sourcePath = viewModel.selectedApp?.path ?? "/Applications/Antigravity.app"

        return VStack(alignment: .leading, spacing: 0) {
            HimalayaSectionHeader(index: "02", title: l10n.uninstallSectionProtected)
            ConcentricCard {
                ProtectedArtifactRow(
                    title: l10n.uninstallProtectedOriginalApp,
                    pathText: sourcePath,
                    isDark: isDark
                )

                HimalayaRowDivider()

                ProtectedArtifactRow(
                    title: l10n.uninstallProtectedUserData,
                    pathText: "~/Library/Application Support/Antigravity",
                    isDark: isDark
                )

                HimalayaRowDivider()

                ProtectedArtifactRow(
                    title: l10n.uninstallProtectedProxyConfig,
                    pathText: "~/Library/Application Support/Himalaya/{config.json, sing-box}",
                    isDark: isDark
                )
            }
        }
    }

    // MARK: - Footer

    private func sheetFooter(mode: RuntimeUninstallMode, isDark: Bool) -> some View {
        let canConfirmStandard: Bool = {
            guard !viewModel.isScanningUninstallInventory,
                  let inventory = viewModel.uninstallInventory
            else { return false }
            return !viewModel.uninstallSelection.isEmpty
                && inventory.hasRemovableItems(for: viewModel.uninstallSelection)
        }()

        return HStack(spacing: 10) {
            if mode == .standard {
                HimalayaDestructiveButton(
                    l10n.forceUninstallMenuItem,
                    systemImage: "bolt.slash",
                    prominence: .subtle,
                    isDisabled: viewModel.isScanningUninstallInventory
                ) {
                    viewModel.escalateToForceUninstallConfirmation()
                }
            }

            Spacer(minLength: 8)

            HimalayaSecondaryButton(l10n.cancel) {
                viewModel.cancelUninstallFlow()
            }

            if mode == .force {
                HimalayaDestructiveButton(
                    l10n.forceUninstallConfirmButton,
                    systemImage: "bolt.fill",
                    prominence: .solid,
                    isDisabled: viewModel.isScanningUninstallInventory
                ) {
                    viewModel.confirmUninstall(l10n: l10n)
                }
            } else {
                HimalayaDestructiveButton(
                    l10n.uninstallConfirmButton,
                    systemImage: "trash",
                    prominence: .solid,
                    isDisabled: !canConfirmStandard
                ) {
                    viewModel.confirmUninstall(l10n: l10n)
                }
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
    }

    private static func formatBytes(_ bytes: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(min(bytes, UInt64(Int64.max))), countStyle: .file)
    }
}

// MARK: - Sub-Rows

private struct UninstallSelectableRow: View {
    let title: String
    let pathText: String
    let metaText: String
    let isAvailable: Bool
    @Binding var isSelected: Bool

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.himalayaTheme) private var theme

    var body: some View {
        let isDark = colorScheme == .dark
        let checkShape = RoundedRectangle(cornerRadius: 5, style: .continuous)

        Button {
            HimalayaHaptics.tap()
            isSelected.toggle()
        } label: {
            HStack(alignment: .center, spacing: 10) {
                ZStack {
                    checkShape
                        .fill(isSelected ? theme.accent : HimalayaColor.controlSurface(isDark))
                        .frame(width: 18, height: 18)
                    checkShape
                        .strokeBorder(
                            isSelected ? theme.accent : HimalayaColor.borderControl(isDark),
                            lineWidth: 1
                        )
                        .frame(width: 18, height: 18)
                    if isSelected {
                        HimalayaIcon("checkmark", size: 10)
                            .foregroundStyle(theme.accentForeground)
                    }
                }

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 8) {
                        Text(title)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(HimalayaColor.textPrimary(isDark))
                            .lineLimit(1)

                        Spacer(minLength: 6)

                        Text(verbatim: metaText)
                            .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(HimalayaColor.textSecondary(isDark))
                            .lineLimit(1)
                    }

                    Text(verbatim: pathText)
                        .font(.system(size: 11, weight: .regular, design: .monospaced))
                        .foregroundStyle(HimalayaColor.textTertiary(isDark))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            .padding(.horizontal, 4)
            .frame(minHeight: HimalayaControlHeight.rowMin)
            .contentShape(Rectangle())
        }
        .buttonStyle(HimalayaPressButtonStyle())
        .focusEffectDisabled()
        .disabled(!isAvailable)
        .opacity(isAvailable ? 1.0 : 0.55)
    }
}

private struct UninstallScanningSpinnerView: View {
    let label: String
    let isDark: Bool

    @State private var showSpinner = false

    var body: some View {
        VStack(spacing: 12) {
            if showSpinner {
                ProgressView()
                    .controlSize(.regular)
                Text(label)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(HimalayaColor.textSecondary(isDark))
            }
        }
        .frame(maxWidth: .infinity, minHeight: 220)
        .padding(24)
        .task {
            do {
                try await Task.sleep(for: .milliseconds(150))
            } catch {
                return
            }
            showSpinner = true
        }
    }
}

private struct ProtectedArtifactRow: View {
    let title: String
    let pathText: String
    let isDark: Bool

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            HimalayaIcon("checkmark.shield.fill", size: 14)
                .foregroundStyle(HimalayaColor.statusGreen(isDark))
                .frame(width: 18, height: 18)

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(HimalayaColor.textPrimary(isDark))
                    .lineLimit(1)

                Text(verbatim: pathText)
                    .font(.system(size: 11, weight: .regular, design: .monospaced))
                    .foregroundStyle(HimalayaColor.textTertiary(isDark))
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 4)
        .frame(minHeight: 42)
    }
}

private struct ForceActionPointRow: View {
    let systemImage: String
    let tint: Color
    let text: String
    let isDark: Bool

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            HimalayaIcon(systemImage, size: 13)
                .foregroundStyle(tint)
                .frame(width: 18, height: 18)
                .padding(.top, 1)

            Text(text)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(HimalayaColor.textPrimary(isDark))
                .fixedSize(horizontal: false, vertical: true)
                .multilineTextAlignment(.leading)

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 4)
        .padding(.vertical, 8)
    }
}
