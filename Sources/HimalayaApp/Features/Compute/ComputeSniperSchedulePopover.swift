import HimalayaCore
import HimalayaDesign
import SwiftUI

/// Progressive-disclosure popover for configuring Scheduled Window GPU Sniping ("定时抢卡").
/// Contains strictly 4 clean control groups:
/// 1. Time window (`HH:mm` start/end, midnight wrap indicator, Once/Daily).
/// 2. Probe cadence (`~30s` / `~60s` / `~120s`, noting `±25%` jitter).
/// 3. Compatible GPU fallback ladder (VRAM-safe via `SniperCandidate.buildCompatibleLadder` + relax `--high-mem`).
/// 4. Guardrails & keep-awake (max probes up to 360, prevent Mac sleep with lid-close note, defer idle shutdown while enforcing `balanceFloorCU`).
struct ComputeSniperSchedulePopover: View {
    @Bindable var viewModel: ComputeViewModel
    let l10n: L10n
    @Binding var isPresented: Bool

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.himalayaTheme) private var theme

    @State private var startTimeDate: Date = ComputeSniperSchedulePopover.dateForMinute(60)
    @State private var endTimeDate: Date = ComputeSniperSchedulePopover.dateForMinute(360)
    @State private var recurrence: SniperRecurrence = .once
    @State private var cadence: SniperCadence = .balanced
    @State private var allowFallbackTiers: Bool = true
    @State private var allowRelaxHighMem: Bool = true
    @State private var maxWindowAttempts: Int = SniperScheduleConfig.defaultWindowAttempts
    @State private var keepMacAwakeInWindow: Bool = true
    @State private var extendIdleGuardOnGrab: Bool = true

    private var startMinute: Int { Self.minuteOfDay(from: startTimeDate) }
    private var endMinute: Int { Self.minuteOfDay(from: endTimeDate) }

    var body: some View {
        let isDark = colorScheme == .dark
        let resolvedSchedule = SniperWindowSchedule(
            startMinute: startMinute,
            endMinute: endMinute,
            recurrence: recurrence
        )
        let previewLadder = SniperCandidate.buildCompatibleLadder(
            from: viewModel.draftConfig,
            model: viewModel.currentModelSpec,
            allowFallbackTiers: allowFallbackTiers,
            allowRelaxHighMem: allowRelaxHighMem
        )
        let bestHours = viewModel.sniperBestHoursSummary
        let canEditOrArm = !viewModel.pipelineMachine.isBusy

        VStack(alignment: .leading, spacing: 12) {
            headerSection(bestHours: bestHours, isDark: isDark)

            HimalayaRowDivider()

            // Group 1: Time Window & Repeat
            windowGroup(resolvedSchedule: resolvedSchedule, isDark: isDark)

            HimalayaRowDivider()

            // Group 2: Probe Cadence
            cadenceGroup(isDark: isDark)

            HimalayaRowDivider()

            // Group 3: Compatible GPU Fallback Ladder
            fallbackGroup(ladder: previewLadder, isDark: isDark)

            HimalayaRowDivider()

            // Group 4: Guardrails & Keep-Awake
            guardrailsGroup(isDark: isDark)

            HimalayaRowDivider()

            footerActions(resolvedSchedule: resolvedSchedule, canArm: canEditOrArm)
        }
        .padding(14)
        .frame(width: 356)
        .onAppear {
            syncFromViewModel()
        }
    }

    // MARK: - Header & Historical Best-Hour Hint

    @ViewBuilder
    private func headerSection(bestHours: [SniperHourWinRateSummary], isDark: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                HimalayaIcon("clock.badge.checkmark", size: 14)
                    .foregroundStyle(theme.accent)
                    .accessibilityHidden(true)
                Text(l10n.computeSniperPopoverTitle)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(HimalayaColor.textPrimary(isDark))
                Spacer()
            }

            if !bestHours.isEmpty {
                let summary = bestHours.map { item in
                    let pct = Int((item.winRate * 100.0).rounded())
                    return String(format: "%02d:00 (%d%%)", item.hourOfDay, pct)
                }.joined(separator: " · ")

                Text(l10n.computeSniperBestHoursHint(summary))
                    .font(.system(size: 11))
                    .monospacedDigit()
                    .foregroundStyle(HimalayaColor.textTertiary(isDark))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: - Group 1: Time Window & Repeat

    @ViewBuilder
    private func windowGroup(resolvedSchedule: SniperWindowSchedule?, isDark: Bool) -> some View {
        let recurrenceOptions: [HimalayaSegmentedOption<SniperRecurrence>] = SniperRecurrence.allCases.map { item in
            HimalayaSegmentedOption(item, title: l10n.computeSniperRecurrenceOption(item))
        }

        VStack(alignment: .leading, spacing: 8) {
            Text(l10n.computeSniperGroupWindowTitle)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(HimalayaColor.textTertiary(isDark))

            HStack(spacing: 10) {
                HStack(spacing: 6) {
                    Text(l10n.computeSniperStartTimeLabel)
                        .font(.system(size: 12))
                        .foregroundStyle(HimalayaColor.textSecondary(isDark))
                    DatePicker(
                        l10n.computeSniperStartTimeLabel,
                        selection: $startTimeDate,
                        displayedComponents: .hourAndMinute
                    )
                    .labelsHidden()
                    .datePickerStyle(.compact)
                }

                Spacer(minLength: 4)

                HStack(spacing: 6) {
                    Text(l10n.computeSniperEndTimeLabel)
                        .font(.system(size: 12))
                        .foregroundStyle(HimalayaColor.textSecondary(isDark))
                    DatePicker(
                        l10n.computeSniperEndTimeLabel,
                        selection: $endTimeDate,
                        displayedComponents: .hourAndMinute
                    )
                    .labelsHidden()
                    .datePickerStyle(.compact)
                }
            }

            HStack(spacing: 8) {
                Text(l10n.computeSniperRecurrenceLabel)
                    .font(.system(size: 12))
                    .foregroundStyle(HimalayaColor.textSecondary(isDark))
                Spacer()
                HimalayaSegmentedControl(options: recurrenceOptions, selection: $recurrence)
            }

            if let valid = resolvedSchedule {
                let hours = valid.durationMinutes / 60
                let mins = valid.durationMinutes % 60
                HStack(spacing: 6) {
                    Text(l10n.computeSniperWindowDurationCaption(hours: hours, minutes: mins))
                        .font(.system(size: 11))
                        .monospacedDigit()
                        .foregroundStyle(HimalayaColor.textTertiary(isDark))
                    if valid.crossesMidnight {
                        Text("· \(l10n.computeSniperCrossesMidnightNote)")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(HimalayaColor.statusAmber(isDark))
                    }
                }
            } else {
                Text(l10n.computeSniperInvalidWindowError)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(HimalayaColor.statusRed(isDark))
            }
        }
    }

    // MARK: - Group 2: Probe Cadence

    @ViewBuilder
    private func cadenceGroup(isDark: Bool) -> some View {
        let cadenceOptions: [HimalayaSegmentedOption<SniperCadence>] = SniperCadence.allCases.map { item in
            HimalayaSegmentedOption(item, title: l10n.computeSniperCadenceShort(item))
        }

        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(l10n.computeSniperGroupCadenceTitle)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(HimalayaColor.textTertiary(isDark))
                Spacer()
                HimalayaSegmentedControl(options: cadenceOptions, selection: $cadence)
            }

            Text(l10n.computeSniperCadenceJitterNote)
                .font(.system(size: 11))
                .foregroundStyle(HimalayaColor.textTertiary(isDark))
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: - Group 3: Compatible GPU Fallback Ladder

    @ViewBuilder
    private func fallbackGroup(ladder: [SniperCandidate], isDark: Bool) -> some View {
        let showRelaxHighMem = viewModel.draftConfig.requestHighMem && viewModel.draftConfig.accelerator.supportsHighMem
        let ladderText = ladder.map(Self.formatCandidate).joined(separator: " → ")

        VStack(alignment: .leading, spacing: 8) {
            Text(l10n.computeSniperGroupFallbackTitle)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(HimalayaColor.textTertiary(isDark))

            HStack(spacing: 8) {
                Text(l10n.computeSniperFallbackToggle)
                    .font(.system(size: 12))
                    .foregroundStyle(HimalayaColor.textPrimary(isDark))
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
                Toggle(l10n.computeSniperFallbackToggle, isOn: $allowFallbackTiers)
                    .labelsHidden()
                    .toggleStyle(HimalayaSwitchToggleStyle())
            }

            if showRelaxHighMem {
                HStack(spacing: 8) {
                    Text(l10n.computeSniperRelaxHighMemToggle)
                        .font(.system(size: 12))
                        .foregroundStyle(HimalayaColor.textSecondary(isDark))
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Toggle(l10n.computeSniperRelaxHighMemToggle, isOn: $allowRelaxHighMem)
                        .labelsHidden()
                        .toggleStyle(HimalayaSwitchToggleStyle())
                }
            }

            Text(l10n.computeSniperLadderPreview(ladderText))
                .font(.system(size: 11))
                .monospacedDigit()
                .foregroundStyle(HimalayaColor.textTertiary(isDark))
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: - Group 4: Guardrails & Keep-Awake

    @ViewBuilder
    private func guardrailsGroup(isDark: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(l10n.computeSniperGroupGuardrailsTitle)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(HimalayaColor.textTertiary(isDark))

            HStack(spacing: 8) {
                Text(l10n.computeSniperMaxAttemptsLabel)
                    .font(.system(size: 12))
                    .foregroundStyle(HimalayaColor.textPrimary(isDark))
                Spacer()
                Text("\(maxWindowAttempts)")
                    .font(.system(size: 12, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(HimalayaColor.textSecondary(isDark))
                Stepper(
                    l10n.computeSniperMaxAttemptsLabel,
                    value: $maxWindowAttempts,
                    in: SniperScheduleConfig.minWindowAttempts...SniperScheduleConfig.maxWindowAttemptsLimit,
                    step: 30
                )
                .labelsHidden()
            }

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 8) {
                    Text(l10n.computeSniperKeepAwakeToggle)
                        .font(.system(size: 12))
                        .foregroundStyle(HimalayaColor.textPrimary(isDark))
                    Spacer()
                    Toggle(l10n.computeSniperKeepAwakeToggle, isOn: $keepMacAwakeInWindow)
                        .labelsHidden()
                        .toggleStyle(HimalayaSwitchToggleStyle())
                }
                Text(l10n.computeSniperKeepAwakeLidNote)
                    .font(.system(size: 11))
                    .foregroundStyle(HimalayaColor.textTertiary(isDark))
            }

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 8) {
                    Text(l10n.computeSniperDeferIdleToggle)
                        .font(.system(size: 12))
                        .foregroundStyle(HimalayaColor.textPrimary(isDark))
                    Spacer()
                    Toggle(l10n.computeSniperDeferIdleToggle, isOn: $extendIdleGuardOnGrab)
                        .labelsHidden()
                        .toggleStyle(HimalayaSwitchToggleStyle())
                }
                Text(l10n.computeSniperDeferIdleFloorNote)
                    .font(.system(size: 11))
                    .foregroundStyle(HimalayaColor.textTertiary(isDark))
            }
        }
    }

    // MARK: - Footer Actions

    @ViewBuilder
    private func footerActions(resolvedSchedule: SniperWindowSchedule?, canArm: Bool) -> some View {
        HStack(spacing: 8) {
            HimalayaSecondaryButton(l10n.computeSniperSaveOnlyAction, isDisabled: resolvedSchedule == nil) {
                guard let valid = resolvedSchedule else { return }
                commitConfig(schedule: valid)
                HimalayaHaptics.snap()
                isPresented = false
            }

            Spacer(minLength: 6)

            HimalayaPrimaryButton(
                l10n.computeSniperArmAction,
                systemImage: "clock.badge.checkmark",
                size: .standard,
                isDisabled: resolvedSchedule == nil || !canArm
            ) {
                guard let valid = resolvedSchedule else { return }
                commitConfig(schedule: valid)
                HimalayaHaptics.tap()
                isPresented = false
                viewModel.startWindowedSniper()
            }
        }
    }

    // MARK: - Helpers

    private func syncFromViewModel() {
        let cfg = viewModel.sniperScheduleConfig
        startTimeDate = Self.dateForMinute(cfg.schedule.startMinute)
        endTimeDate = Self.dateForMinute(cfg.schedule.endMinute)
        recurrence = cfg.schedule.recurrence
        cadence = cfg.cadence
        allowFallbackTiers = cfg.allowFallbackTiers
        allowRelaxHighMem = cfg.allowRelaxHighMem
        maxWindowAttempts = cfg.maxWindowAttempts
        keepMacAwakeInWindow = cfg.keepMacAwakeInWindow
        extendIdleGuardOnGrab = cfg.extendIdleGuardOnGrab
    }

    private func commitConfig(schedule: SniperWindowSchedule) {
        let updated = SniperScheduleConfig(
            enabled: viewModel.sniperScheduleConfig.enabled,
            schedule: schedule,
            cadence: cadence,
            allowFallbackTiers: allowFallbackTiers,
            allowRelaxHighMem: allowRelaxHighMem,
            keepMacAwakeInWindow: keepMacAwakeInWindow,
            extendIdleGuardOnGrab: extendIdleGuardOnGrab,
            maxWindowAttempts: maxWindowAttempts
        )
        viewModel.updateSniperScheduleConfig(updated)
    }

    private static func dateForMinute(_ minuteOfDay: Int) -> Date {
        let cal = Calendar.current
        let dayStart = cal.startOfDay(for: Date())
        let mins = max(0, min(SniperWindowSchedule.minutesPerDay - 1, minuteOfDay))
        return cal.date(bySettingHour: mins / 60, minute: mins % 60, second: 0, of: dayStart) ?? dayStart
    }

    private static func minuteOfDay(from date: Date) -> Int {
        let cal = Calendar.current
        let h = cal.component(.hour, from: date)
        let m = cal.component(.minute, from: date)
        return h * 60 + m
    }

    static func formatCandidate(_ candidate: SniperCandidate) -> String {
        var name = candidate.accelerator.cliFlagValue
        if candidate.require80GB {
            name += " (80G)"
        } else if candidate.requestHighMem {
            name += " (HM)"
        }
        return name
    }

    static func formatWindowRange(_ schedule: SniperWindowSchedule) -> String {
        let sh = schedule.startMinute / 60
        let sm = schedule.startMinute % 60
        let eh = schedule.endMinute / 60
        let em = schedule.endMinute % 60
        return String(format: "%02d:%02d–%02d:%02d", sh, sm, eh, em)
    }
}
