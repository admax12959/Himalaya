import HimalayaCore
import HimalayaDesign
import SwiftUI

/// Progressive-disclosure popover for Scheduled Window GPU Sniping ("定时抢卡").
/// CE #14: Wired through `ComputePopoverToken.sniperSchedule` & `ComputeStageUXMachine` so all Compute popovers share one mutex and `Escape` dismisses it.
struct ComputeSniperSchedulePopover: View {
    @Bindable var viewModel: ComputeViewModel
    let l10n: L10n

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.himalayaTheme) private var theme

    @State private var startTimeDate = ComputeSniperSchedulePopover.dateForMinute(60)
    @State private var endTimeDate = ComputeSniperSchedulePopover.dateForMinute(360)
    @State private var recurrence: SniperRecurrence = .once
    @State private var cadence: SniperCadence = .balanced
    @State private var allowFallbackTiers = true
    @State private var allowRelaxHighMem = true
    @State private var maxWindowAttempts = SniperScheduleConfig.defaultWindowAttempts
    @State private var keepMacAwakeInWindow = true
    @State private var extendIdleGuardOnGrab = true

    private static let sharedCalendar = Calendar.autoupdatingCurrent
    private var startMinute: Int { Self.minuteOfDay(from: startTimeDate) }
    private var endMinute: Int { Self.minuteOfDay(from: endTimeDate) }

    var body: some View {
        let isDark = colorScheme == .dark
        let resolvedSchedule = SniperWindowSchedule(startMinute: startMinute, endMinute: endMinute, recurrence: recurrence)
        let previewLadder = SniperCandidate.buildCompatibleLadder(
            from: viewModel.draftConfig, model: viewModel.currentModelSpec,
            allowFallbackTiers: allowFallbackTiers, allowRelaxHighMem: allowRelaxHighMem
        )
        let bestHours = viewModel.sniperBestHoursSummary
        let canArm = !viewModel.pipelineMachine.isBusy

        ComputePopoverContainer(width: 356, padding: 14, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    HimalayaIcon("clock.badge.checkmark", size: 14).foregroundStyle(theme.accent).accessibilityHidden(true)
                    Text(l10n.computeSniperPopoverTitle).font(.system(size: 13.5, weight: .semibold)).foregroundStyle(HimalayaColor.textPrimary(isDark))
                    Spacer()
                }
                if !bestHours.isEmpty {
                    let summary = bestHours.map { String(format: "%02d:00 (%d%%)", $0.hourOfDay, Int(($0.winRate * 100.0).rounded())) }.joined(separator: " · ")
                    Text(l10n.computeSniperBestHoursHint(summary)).font(.system(size: 11)).monospacedDigit()
                        .foregroundStyle(HimalayaColor.textTertiary(isDark)).fixedSize(horizontal: false, vertical: true)
                }
            }

            HimalayaRowDivider()
            windowGroup(resolvedSchedule: resolvedSchedule, isDark: isDark)
            HimalayaRowDivider()
            cadenceGroup(isDark: isDark)
            HimalayaRowDivider()
            fallbackGroup(ladder: previewLadder, isDark: isDark)
            HimalayaRowDivider()
            guardrailsGroup(isDark: isDark)
            HimalayaRowDivider()

            HStack(spacing: 8) {
                HimalayaSecondaryButton(l10n.computeSniperSaveOnlyAction, isDisabled: resolvedSchedule == nil) {
                    guard let valid = resolvedSchedule else { return }
                    commitConfig(schedule: valid); HimalayaHaptics.snap(); viewModel.sendUXEvent(.closePopover)
                }
                Spacer(minLength: 6)
                HimalayaPrimaryButton(l10n.computeSniperArmAction, systemImage: "clock.badge.checkmark", size: .standard, isDisabled: resolvedSchedule == nil || !canArm) {
                    guard let valid = resolvedSchedule else { return }
                    commitConfig(schedule: valid); HimalayaHaptics.tap(); viewModel.sendUXEvent(.closePopover); viewModel.startWindowedSniper()
                }
            }
        }
        .onAppear { syncFromViewModel() }
    }

    private func windowGroup(resolvedSchedule: SniperWindowSchedule?, isDark: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(l10n.computeSniperGroupWindowTitle).font(.system(size: 11.5, weight: .semibold)).foregroundStyle(HimalayaColor.textTertiary(isDark))
            HStack(spacing: 10) {
                timePicker(label: l10n.computeSniperStartTimeLabel, selection: $startTimeDate, isDark: isDark)
                Spacer(minLength: 4)
                timePicker(label: l10n.computeSniperEndTimeLabel, selection: $endTimeDate, isDark: isDark)
            }
            HStack(spacing: 8) {
                Text(l10n.computeSniperRecurrenceLabel).font(.system(size: 12)).foregroundStyle(HimalayaColor.textSecondary(isDark))
                Spacer()
                HimalayaSegmentedControl(options: SniperRecurrence.allCases.map { HimalayaSegmentedOption($0, title: l10n.computeSniperRecurrenceOption($0)) }, selection: $recurrence)
            }
            if let valid = resolvedSchedule {
                HStack(spacing: 6) {
                    Text(l10n.computeSniperWindowDurationCaption(hours: valid.durationMinutes / 60, minutes: valid.durationMinutes % 60))
                        .font(.system(size: 11)).monospacedDigit().foregroundStyle(HimalayaColor.textTertiary(isDark))
                    if valid.crossesMidnight {
                        Text("· \(l10n.computeSniperCrossesMidnightNote)").font(.system(size: 11, weight: .medium)).foregroundStyle(HimalayaColor.statusAmber(isDark))
                    }
                }
            } else {
                Text(l10n.computeSniperInvalidWindowError).font(.system(size: 11, weight: .medium)).foregroundStyle(HimalayaColor.statusRed(isDark))
            }
        }
    }

    private func timePicker(label: String, selection: Binding<Date>, isDark: Bool) -> some View {
        HStack(spacing: 6) {
            Text(label).font(.system(size: 12)).foregroundStyle(HimalayaColor.textSecondary(isDark))
            DatePicker(label, selection: selection, displayedComponents: .hourAndMinute).labelsHidden().datePickerStyle(.compact)
        }
    }

    private func cadenceGroup(isDark: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(l10n.computeSniperGroupCadenceTitle).font(.system(size: 11.5, weight: .semibold)).foregroundStyle(HimalayaColor.textTertiary(isDark))
                Spacer()
                HimalayaSegmentedControl(options: SniperCadence.allCases.map { HimalayaSegmentedOption($0, title: l10n.computeSniperCadenceShort($0)) }, selection: $cadence)
            }
            Text(l10n.computeSniperCadenceJitterNote).font(.system(size: 11)).foregroundStyle(HimalayaColor.textTertiary(isDark)).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func fallbackGroup(ladder: [SniperCandidate], isDark: Bool) -> some View {
        let showRelaxHighMem = viewModel.draftConfig.requestHighMem && viewModel.draftConfig.accelerator.supportsHighMem
        return VStack(alignment: .leading, spacing: 8) {
            Text(l10n.computeSniperGroupFallbackTitle).font(.system(size: 11.5, weight: .semibold)).foregroundStyle(HimalayaColor.textTertiary(isDark))
            toggleRow(l10n.computeSniperFallbackToggle, isOn: $allowFallbackTiers, secondary: false, isDark: isDark)
            if showRelaxHighMem { toggleRow(l10n.computeSniperRelaxHighMemToggle, isOn: $allowRelaxHighMem, secondary: true, isDark: isDark) }
            Text(l10n.computeSniperLadderPreview(ladder.map(Self.formatCandidate).joined(separator: " → ")))
                .font(.system(size: 11)).monospacedDigit().foregroundStyle(HimalayaColor.textTertiary(isDark)).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func guardrailsGroup(isDark: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(l10n.computeSniperGroupGuardrailsTitle).font(.system(size: 11.5, weight: .semibold)).foregroundStyle(HimalayaColor.textTertiary(isDark))
            HStack(spacing: 8) {
                Text(l10n.computeSniperMaxAttemptsLabel).font(.system(size: 12)).foregroundStyle(HimalayaColor.textPrimary(isDark))
                Spacer()
                Text("\(maxWindowAttempts)").font(.system(size: 12, weight: .semibold)).monospacedDigit().foregroundStyle(HimalayaColor.textSecondary(isDark))
                Stepper(l10n.computeSniperMaxAttemptsLabel, value: $maxWindowAttempts, in: SniperScheduleConfig.minWindowAttempts...SniperScheduleConfig.maxWindowAttemptsLimit, step: 30).labelsHidden()
            }
            toggleRow(l10n.computeSniperKeepAwakeToggle, note: l10n.computeSniperKeepAwakeLidNote, isOn: $keepMacAwakeInWindow, secondary: false, isDark: isDark)
            toggleRow(l10n.computeSniperDeferIdleToggle, note: l10n.computeSniperDeferIdleFloorNote, isOn: $extendIdleGuardOnGrab, secondary: false, isDark: isDark)
        }
    }

    private func toggleRow(_ label: String, note: String? = nil, isOn: Binding<Bool>, secondary: Bool, isDark: Bool) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 8) {
                Text(label).font(.system(size: 12)).foregroundStyle(secondary ? HimalayaColor.textSecondary(isDark) : HimalayaColor.textPrimary(isDark))
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
                Toggle(label, isOn: isOn).labelsHidden().toggleStyle(HimalayaSwitchToggleStyle())
            }
            if let note {
                Text(note).font(.system(size: 11)).foregroundStyle(HimalayaColor.textTertiary(isDark))
            }
        }
    }

    private func syncFromViewModel() {
        let cfg = viewModel.sniperScheduleConfig
        startTimeDate = Self.dateForMinute(cfg.schedule.startMinute); endTimeDate = Self.dateForMinute(cfg.schedule.endMinute)
        recurrence = cfg.schedule.recurrence; cadence = cfg.cadence
        allowFallbackTiers = cfg.allowFallbackTiers; allowRelaxHighMem = cfg.allowRelaxHighMem
        maxWindowAttempts = cfg.maxWindowAttempts; keepMacAwakeInWindow = cfg.keepMacAwakeInWindow
        extendIdleGuardOnGrab = cfg.extendIdleGuardOnGrab
    }

    private func commitConfig(schedule: SniperWindowSchedule) {
        viewModel.updateSniperScheduleConfig(SniperScheduleConfig(
            enabled: viewModel.sniperScheduleConfig.enabled, schedule: schedule, cadence: cadence,
            allowFallbackTiers: allowFallbackTiers, allowRelaxHighMem: allowRelaxHighMem,
            keepMacAwakeInWindow: keepMacAwakeInWindow, extendIdleGuardOnGrab: extendIdleGuardOnGrab,
            maxWindowAttempts: maxWindowAttempts
        ))
    }

    private static func dateForMinute(_ minuteOfDay: Int) -> Date {
        let dayStart = sharedCalendar.startOfDay(for: Date())
        let mins = max(0, min(SniperWindowSchedule.minutesPerDay - 1, minuteOfDay))
        return sharedCalendar.date(bySettingHour: mins / 60, minute: mins % 60, second: 0, of: dayStart) ?? dayStart
    }

    private static func minuteOfDay(from date: Date) -> Int {
        sharedCalendar.component(.hour, from: date) * 60 + sharedCalendar.component(.minute, from: date)
    }

    static func formatCandidate(_ candidate: SniperCandidate) -> String {
        candidate.accelerator.cliFlagValue + (candidate.require80GB ? " (80G)" : (candidate.requestHighMem ? " (HM)" : ""))
    }

    static func formatWindowRange(_ schedule: SniperWindowSchedule) -> String {
        String(format: "%02d:%02d–%02d:%02d", schedule.startMinute / 60, schedule.startMinute % 60, schedule.endMinute / 60, schedule.endMinute % 60)
    }
}
