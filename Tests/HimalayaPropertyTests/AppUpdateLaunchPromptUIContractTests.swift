import Foundation
import Testing
import HimalayaCore
@testable import HimalayaFeatures

@Suite("App Update Launch Prompt UI, Localization & Design-System Contracts")
struct AppUpdateLaunchPromptUIContractTests {

    private var repoRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private func nonCommentLines(in source: String) -> [(lineNumber: Int, text: String)] {
        source.components(separatedBy: .newlines).enumerated().compactMap { index, line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("//") || trimmed.hasPrefix("/*") || trimmed.hasPrefix("*") {
                return nil
            }
            return (index + 1, line)
        }
    }

    // MARK: - 1. Open Sanctuary Chrome, Banned APIs, Coyote Popover, Reduce Motion & DisplayLink Safety

    @Test("AppUpdateLaunchPromptSheet enforces HimalayaSheetChrome, Open Sanctuary borderless ledger, PopoverHoverPhase, reduceMotion, @Sendable ForEach, and zero banned APIs")
    func verifyLaunchPromptSheetDesignAndSafetyContracts() throws {
        let sheetURL = repoRoot.appendingPathComponent("Sources/HimalayaApp/Features/Settings/AppUpdateLaunchPromptSheet.swift")
        let source = try String(contentsOf: sheetURL, encoding: .utf8)
        let codeLines = nonCommentLines(in: source)
        let codeOnly = codeLines.map(\.text).joined(separator: "\n")

        // Unified fixed-height chrome (520 x 460) and zero box-in-box release-note cards
        #expect(codeOnly.contains("HimalayaSheetChrome("), "AppUpdateLaunchPromptSheet must adopt HimalayaSheetChrome")
        #expect(codeOnly.contains("size: .standard"), "AppUpdateLaunchPromptSheet must use fixed .standard (520x460) sheet size")
        #expect(!codeOnly.contains("ConcentricCard"), "Open Sanctuary prompt must not wrap release notes in box-in-box ConcentricCard")

        // Mandatory coyote-time trust popover, hitstop/150ms indicator slot, reuse of ReleaseNoteSectionParser, and reduceMotion
        #expect(codeOnly.contains("PopoverHoverPhase"), "Trust Pill must use PopoverHoverPhase coyote-time FSM")
        #expect(codeOnly.contains("PopoverTriggerState"), "Trust Pill must use PopoverTriggerState click/hover FSM")
        #expect(codeOnly.contains("ReleaseNoteSectionParser.extractDisplayLines"), "Highlights ledger must reuse ReleaseNoteSectionParser.extractDisplayLines")
        #expect(codeOnly.contains("LeadingIndicatorSlot("), "Skip persistence & hitstop must use LeadingIndicatorSlot (single 150ms gate)")
        #expect(codeOnly.contains("HimalayaPeakMark("), "Hero emblem must use nonisolated Shape-backed HimalayaPeakMark")
        #expect(codeOnly.contains("@Environment(\\.accessibilityReduceMotion)"), "Animated prompt views must respect accessibilityReduceMotion")
        #expect(codeOnly.contains("HimalayaMotion."), "Transitions must use HimalayaMotion tokens (<250ms)")
        #expect(codeOnly.contains("HimalayaHaptics."), "Interactive actions must pair with HimalayaHaptics")
        #expect(codeOnly.contains("viewModel.cancelActiveUpdate()"), "In-place download must expose Cancel liveness button")

        // DisplayLink Stage 5 safety: every ForEach closure MUST be @Sendable
        let forEachRegex = try NSRegularExpression(pattern: #"\bForEach\s*\([^)]*\)\s*\{([^\n]*)"#)
        let nsRange = NSRange(codeOnly.startIndex..<codeOnly.endIndex, in: codeOnly)
        let forEachMatches = forEachRegex.matches(in: codeOnly, range: nsRange)
        #expect(!forEachMatches.isEmpty, "Anti-vacuous-truth guard: expected >= 1 ForEach in AppUpdateLaunchPromptSheet.swift")
        for match in forEachMatches {
            if let headerRange = Range(match.range(at: 1), in: codeOnly) {
                let closureHeader = String(codeOnly[headerRange])
                #expect(
                    closureHeader.contains("@Sendable"),
                    "ForEach closure must be @Sendable for DisplayLink safety: \(closureHeader)"
                )
            }
        }

        // Banned APIs & layout hazards
        let bannedTokens = [
            ".brightness(",
            "Canvas(",
            "Canvas {",
            "ViewThatFits",
            ".menuStyle(.borderlessButton)",
            "DateFormatter",
            "NumberFormatter",
            "Binding(",
            "try!",
            "isTriggerHovered",
            "isCardHovered",
            "Group {"
        ]
        for token in bannedTokens {
            #expect(!codeOnly.contains(token), "Forbidden token `\(token)` found in AppUpdateLaunchPromptSheet.swift")
        }

        // Zero raw ScrollView and zero subpixel .offset
        let rawScrollRegex = try NSRegularExpression(pattern: #"(?<![A-Za-z0-9_])ScrollView\s*[({]"#)
        let subpixelOffsetRegex = try NSRegularExpression(pattern: #"\.offset\([^)]*(?:x|y):\s*-?\d+\.\d+"#)
        #expect(rawScrollRegex.firstMatch(in: codeOnly, range: nsRange) == nil, "Raw SwiftUI ScrollView is forbidden")
        #expect(subpixelOffsetRegex.firstMatch(in: codeOnly, range: nsRange) == nil, "Subpixel .offset is forbidden")

        // Skip button must NEVER pair with .keyboardShortcut(.defaultAction)
        let skipRange = try #require(codeOnly.range(of: "private struct SkipVersionCoyoteButton"))
        let skipSection = String(codeOnly[skipRange.lowerBound...])
        let skipEnd = skipSection.range(of: "private struct LaunchPromptProgressFooterView")?.lowerBound ?? skipSection.endIndex
        let skipBody = String(skipSection[..<skipEnd])
        #expect(!skipBody.contains(".defaultAction"), "Skip button must never pair with .defaultAction shortcut")
        #expect(skipBody.contains(".help("), "Skip button must declare .help tooltip")
        #expect(skipBody.contains(".accessibilityLabel("), "Skip button must declare .accessibilityLabel")
        #expect(skipBody.contains("if isHovered {"), "Mouse-click arming must immediately pause disarm timer while pointer remains hovered (D-4)")
        #expect(skipBody.contains("onHoverChanged(true)"), "Mouse-click arming must invoke onHoverChanged(true) when hovered (D-4)")

        // D-4 & D-5 regression guards: background checks never grey out Skip/CTA, no unrelated viewModel.errorMessage leakage,
        // and collapsed highlight cap shrinks to 2 when an inline error banner is visible so resting height stays < 310pt.
        #expect(!codeOnly.contains("viewModel.errorMessage"), "Launch prompt must render viewModel.launchPromptErrorMessage only (D-5)")
        #expect(codeOnly.contains("collapsedHighlightLimitWithError = 2"), "Resting collapsed limit must drop to 2 when inline error is shown to prevent resting scrollbar (D-5)")
        #expect(codeOnly.contains("isDisabled: isInFlightUpdate"), "Skip button must only disable during in-flight update, never background checks (D-4)")

        // Standalone progress strip above footer, close-lock disabling, verified green consistency, and non-repetitive CTA
        #expect(codeOnly.contains("statusStrip: {"), "Progress bar must live in dedicated full-width statusStrip above footer, never cramped in leadingFooter")
        #expect(codeOnly.contains("showsStatusStrip: isInFlightUpdate"), "statusStrip must only appear during in-flight download/relaunch")
        #expect(codeOnly.contains("isCloseDisabled: isCloseLocked"), "Header xmark and Remind Later must be genuinely disabled while persisting skip or relaunching")
        #expect(codeOnly.contains("iconTone: isTrustVerified ? .green : .accent"), "Sheet iconTone must remain green verified while launching/scheduled for relaunch")
        #expect(codeOnly.contains("l10n.updatePromptRestarting"), "Scheduled relaunch primary CTA must use concise Restarting label instead of repeating progress strip title")
        let leadingFooterStart = try #require(codeOnly.range(of: "leadingFooter: {"))
        let primaryFooterStart = try #require(codeOnly.range(of: "primaryFooter: {"))
        let leadingFooterSlice = String(codeOnly[leadingFooterStart.upperBound..<primaryFooterStart.lowerBound])
        #expect(!leadingFooterSlice.contains("LaunchPromptProgressFooterView"), "LaunchPromptProgressFooterView must NOT be placed inside leadingFooter")
    }

    // MARK: - 2. MainWorkspaceRootView Sheet Wiring & Progress Redraw Isolation

    @Test("MainWorkspaceRootView mounts AppUpdateLaunchPromptSheet via $appUpdateViewModel.isLaunchPromptPresented without observing download progress")
    func verifyMainWorkspaceRootViewSheetIsolation() throws {
        let rootURL = repoRoot.appendingPathComponent("Sources/HimalayaApp/App/MainWorkspaceRootView.swift")
        let source = try String(contentsOf: rootURL, encoding: .utf8)
        let codeOnly = nonCommentLines(in: source).map(\.text).joined(separator: "\n")

        #expect(codeOnly.contains(".sheet(isPresented: $appUpdateViewModel.isLaunchPromptPresented)"))
        #expect(codeOnly.contains("AppUpdateLaunchPromptSheet("))
        #expect(!codeOnly.contains("Binding("), "MainWorkspaceRootView must never construct inline Binding(")
        #expect(!codeOnly.contains("overallProgressFraction"), "MainWorkspaceRootView must never observe overallProgressFraction (prevents root redraws on download ticks)")
        #expect(!codeOnly.contains("progressSnapshot"), "MainWorkspaceRootView must never observe progressSnapshot")
    }

    // MARK: - 3. Pure Editorial Highlight Parser & Graceful Degradation

    @Test("UpdatePromptHighlightParser splits lead titles, strips SHA-256 boilerplate, formats asset sizes without ICU, and degrades cleanly on empty notes")
    func verifyHighlightParserAndGracefulDegradation() {
        let sampleNotes = """
        ## Himalaya v0.12.0

        ### 更新内容
        - **TUN 透明代理精准识别**：区分 TUN / 旁路由海外同出口与双路同源泄漏，消除误报。
        - Full-Width Calendar: New 6x7 date range selector with zero jitter.
        - General stability fix without separator

        ### SHA-256 Checksums
        | File | SHA-256 |
        | --- | --- |
        | Himalaya-0.12.0-arm64.dmg | abcdef |
        """

        let items = UpdatePromptHighlightParser.extractHighlights(from: sampleNotes)
        #expect(items.count == 3)

        #expect(items[0].title == "TUN 透明代理精准识别")
        #expect(items[0].detail.contains("消除误报"))

        #expect(items[1].title == "Full-Width Calendar")
        #expect(items[1].detail.contains("6x7 date range selector"))

        #expect(items[2].title == nil)
        #expect(items[2].detail == "General stability fix without separator")

        // Graceful degradation on offline / empty notes
        #expect(UpdatePromptHighlightParser.extractHighlights(from: "").isEmpty)
        #expect(UpdatePromptHighlightParser.extractHighlights(from: "   \n\n  ").isEmpty)

        // Zero-ICU asset size formatting
        #expect(UpdatePromptHighlightParser.formatAssetSize(0) == nil)
        #expect(UpdatePromptHighlightParser.formatAssetSize(-10) == nil)
        #expect(UpdatePromptHighlightParser.formatAssetSize(512_000) == "500 KB")
        #expect(UpdatePromptHighlightParser.formatAssetSize(23_488_102) == "22.4 MB")

        // Architecture label extraction
        #expect(UpdatePromptHighlightParser.architectureLabel(for: "Himalaya-0.12.0-arm64.dmg") == "arm64")
        #expect(UpdatePromptHighlightParser.architectureLabel(for: "Himalaya-0.12.0-x86_64.dmg") == "x86_64")
        #expect(UpdatePromptHighlightParser.architectureLabel(for: "Himalaya-0.12.0-universal.dmg") == "universal")
    }

    // MARK: - 4. Complete 5-Language Localization Coverage

    @Test("All 5 resolved languages return non-empty, parameter-interpolated L10n strings for the next-launch update prompt")
    func verifyFiveLanguageLocalizationCoverage() {
        let allLanguages: [ResolvedLanguage] = [.en, .zhHans, .zhHant, .ja, .de]
        var seenTitles: Set<String> = []
        var seenSkipLabels: Set<String> = []

        for resolved in allLanguages {
            let l10n = L10n(resolved: resolved)
            let staticStrings: [(name: String, value: String)] = [
                ("updatePromptTitle", l10n.updatePromptTitle),
                ("updatePromptTrustVerified", l10n.updatePromptTrustVerified),
                ("updatePromptTrustAvailable", l10n.updatePromptTrustAvailable),
                ("updatePromptTrustPopoverTitle", l10n.updatePromptTrustPopoverTitle),
                ("updatePromptTrustPopoverVerifiedBody", l10n.updatePromptTrustPopoverVerifiedBody),
                ("updatePromptTrustPopoverAvailableBody", l10n.updatePromptTrustPopoverAvailableBody),
                ("updatePromptTrustHelp", l10n.updatePromptTrustHelp),
                ("updatePromptHighlightsHeading", l10n.updatePromptHighlightsHeading),
                ("updatePromptFullChangelog", l10n.updatePromptFullChangelog),
                ("updatePromptCollapseMore", l10n.updatePromptCollapseMore),
                ("updatePromptFallbackTitle", l10n.updatePromptFallbackTitle),
                ("updatePromptFallbackBody", l10n.updatePromptFallbackBody),
                ("updatePromptSkipVersion", l10n.updatePromptSkipVersion),
                ("updatePromptSkipVersionHelp", l10n.updatePromptSkipVersionHelp),
                ("updatePromptPersistingSkip", l10n.updatePromptPersistingSkip),
                ("updatePromptRemindLater", l10n.updatePromptRemindLater),
                ("updatePromptRestartNow", l10n.updatePromptRestartNow),
                ("updatePromptRelaunchScheduled", l10n.updatePromptRelaunchScheduled),
                ("updatePromptRestarting", l10n.updatePromptRestarting),
                ("updatePromptSkipSaveFailed", l10n.updatePromptSkipSaveFailed),
                ("updateSkippedShort", l10n.updateSkippedShort)
            ]

            for entry in staticStrings {
                let trimmed = entry.value.trimmingCharacters(in: .whitespacesAndNewlines)
                #expect(!trimmed.isEmpty, "L10n.\(entry.name) must be non-empty for \(resolved.rawValue)")
            }

            let expandText = l10n.updatePromptExpandMore(4)
            #expect(expandText.contains("4"), "updatePromptExpandMore must interpolate count for \(resolved.rawValue)")

            let confirmSkipText = l10n.updatePromptConfirmSkip("v0.12.0")
            #expect(confirmSkipText.contains("v0.12.0"), "updatePromptConfirmSkip must interpolate tag for \(resolved.rawValue)")

            let skippedConfirmedText = l10n.updatePromptSkippedConfirmed("v0.12.0")
            #expect(skippedConfirmedText.contains("v0.12.0"), "updatePromptSkippedConfirmed must interpolate tag for \(resolved.rawValue)")

            let skippedHelpText = l10n.updateSkippedHelp("v0.12.0")
            #expect(skippedHelpText.contains("v0.12.0"), "updateSkippedHelp must interpolate tag for \(resolved.rawValue)")

            seenTitles.insert(l10n.updatePromptTitle)
            seenSkipLabels.insert(l10n.updatePromptSkipVersion)
        }

        // Anti-vacuous-truth guard: ensure languages are genuinely localized (not English copy-pasted across all 5)
        #expect(seenTitles.count >= 4, "Expected distinct localized prompt titles across languages")
        #expect(seenSkipLabels.count == 5, "Expected distinct localized skip labels across all 5 languages")
    }

    // MARK: - 5. Multi-Channel UI Contracts, Stage Badges & 5-Language Coverage

    @Test("SettingsModuleView, AppUpdateLaunchPromptSheet, and ReleaseNotesSheet enforce release stage badges, channel selector progressive disclosure, and zero banned APIs")
    func verifyMultiChannelAndStageBadgeUIContracts() throws {
        let settingsURL = repoRoot.appendingPathComponent("Sources/HimalayaApp/Features/Settings/SettingsModuleView.swift")
        let settingsSource = try String(contentsOf: settingsURL, encoding: .utf8)
        let settingsCodeOnly = nonCommentLines(in: settingsSource).map(\.text).joined(separator: "\n")

        #expect(settingsCodeOnly.contains("SettingsUpdateChannelRowView"), "Settings Card 04 must mount SettingsUpdateChannelRowView")
        #expect(settingsCodeOnly.contains("HimalayaHelpPopoverTrigger("), "Channel selector must pair with HimalayaHelpPopoverTrigger progressive disclosure")
        #expect(settingsCodeOnly.contains("isRunningPrereleaseOnStricterChannel"), "Settings Card 04 must surface gentle notice when running prerelease on stricter channel")
        #expect(settingsCodeOnly.contains("currentReleaseStage.isPrerelease"), "Settings version row must render stage badge for prerelease builds")
        #expect(settingsCodeOnly.contains("isLoading: viewModel.isLaunchingRelaunchSwap"), "Settings update button must stop spinning once relaunch is scheduled")
        #expect(settingsCodeOnly.contains("isConfirmed: viewModel.isRelaunchScheduled"), "Settings update button must show confirmed state once relaunch is scheduled")
        #expect(settingsCodeOnly.contains("isDisabled: viewModel.isLaunchingRelaunchSwap || viewModel.isRelaunchScheduled"), "Release notes icon button must disable during relaunch swap")
        #expect(!settingsCodeOnly.contains("Binding("), "SettingsModuleView must never construct inline Binding(get:set:)")
        #expect(!settingsCodeOnly.contains("ViewThatFits"), "SettingsModuleView must never use ViewThatFits")

        // Safe termination routing contract: neither AppUpdateViewModel nor StatusBarPopoverView may call NSApp.terminate(nil) directly
        let updateVMURL = repoRoot.appendingPathComponent("Sources/HimalayaApp/Features/Settings/AppUpdateViewModel.swift")
        let updateVMCode = nonCommentLines(in: try String(contentsOf: updateVMURL, encoding: .utf8)).map(\.text).joined(separator: "\n")
        #expect(!updateVMCode.contains("NSApp.terminate("), "AppUpdateViewModel must route exit through SafeAppTermination, never direct NSApp.terminate")
        #expect(updateVMCode.contains("SafeAppTermination.requestSafeTermination("), "AppUpdateViewModel must call SafeAppTermination.requestSafeTermination")

        let statusPopoverURL = repoRoot.appendingPathComponent("Sources/HimalayaApp/App/StatusBarPopoverView.swift")
        let statusPopoverCode = nonCommentLines(in: try String(contentsOf: statusPopoverURL, encoding: .utf8)).map(\.text).joined(separator: "\n")
        #expect(!statusPopoverCode.contains("NSApp.terminate("), "StatusBarPopoverView must route Quit through SafeAppTermination, never direct NSApp.terminate")
        #expect(statusPopoverCode.contains("SafeAppTermination.requestSafeTermination("), "StatusBarPopoverView must call SafeAppTermination.requestSafeTermination")

        // HimalayaSheetChrome fixed dimensions & new statusStrip/isCloseDisabled API
        let chromeURL = repoRoot.appendingPathComponent("Sources/HimalayaDesign/Components/HimalayaSheetChrome.swift")
        let chromeCode = nonCommentLines(in: try String(contentsOf: chromeURL, encoding: .utf8)).map(\.text).joined(separator: "\n")
        #expect(chromeCode.contains("case .standard: return 520") && chromeCode.contains("case .standard: return 460"))
        #expect(chromeCode.contains("public let isCloseDisabled: Bool"))
        #expect(chromeCode.contains("StatusStrip: View"))

        let promptURL = repoRoot.appendingPathComponent("Sources/HimalayaApp/Features/Settings/AppUpdateLaunchPromptSheet.swift")
        let promptSource = try String(contentsOf: promptURL, encoding: .utf8)
        let promptCodeOnly = nonCommentLines(in: promptSource).map(\.text).joined(separator: "\n")
        #expect(promptCodeOnly.contains("release.releaseStage.isPrerelease"), "Launch prompt must display precise stage badge for prereleases")
        #expect(promptCodeOnly.contains("l10n.releaseStageBadge("), "Launch prompt must localize stage badge via L10n")
        #expect(promptCodeOnly.contains("l10n.updatePromptTrustPrereleaseAvailable"), "Launch prompt trust pill must distinguish prereleases")

        let notesURL = repoRoot.appendingPathComponent("Sources/HimalayaApp/Features/Settings/ReleaseNotesSheet.swift")
        let notesSource = try String(contentsOf: notesURL, encoding: .utf8)
        let notesCodeOnly = nonCommentLines(in: notesSource).map(\.text).joined(separator: "\n")
        #expect(notesCodeOnly.contains("entry.releaseStage"), "ReleaseNotesSheet must render per-stage badges via entry.releaseStage")
        #expect(notesCodeOnly.contains("l10n.releaseStageBadge("), "ReleaseNotesSheet must source stage badge labels from L10n")
        #expect(!notesCodeOnly.contains("Binding("), "ReleaseNotesSheet must never construct inline Binding(get:set:)")
        #expect(!notesCodeOnly.contains(".brightness("), "ReleaseNotesSheet must never use .brightness(")
    }

    @Test("All 5 resolved languages return non-empty localized strings for update channels, stage badges, and stricter-channel notice")
    func verifyFiveLanguageChannelAndStageLocalizationCoverage() {
        let allLanguages: [ResolvedLanguage] = [.en, .zhHans, .zhHant, .ja, .de]
        var seenChannelLabels: Set<String> = []
        var seenStableTitles: Set<String> = []
        var seenNotices: Set<String> = []

        for resolved in allLanguages {
            let l10n = L10n(resolved: resolved)
            let channelLabel = l10n.updateChannelLabel.trimmingCharacters(in: .whitespacesAndNewlines)
            #expect(!channelLabel.isEmpty, "updateChannelLabel must be non-empty for \(resolved.rawValue)")
            seenChannelLabels.insert(channelLabel)

            let helpTitle = l10n.updateChannelHelpTitle.trimmingCharacters(in: .whitespacesAndNewlines)
            let helpTooltip = l10n.updateChannelHelpTooltip.trimmingCharacters(in: .whitespacesAndNewlines)
            let preTrust = l10n.updatePromptTrustPrereleaseAvailable.trimmingCharacters(in: .whitespacesAndNewlines)
            #expect(!helpTitle.isEmpty, "updateChannelHelpTitle must be non-empty for \(resolved.rawValue)")
            #expect(!helpTooltip.isEmpty, "updateChannelHelpTooltip must be non-empty for \(resolved.rawValue)")
            #expect(!preTrust.isEmpty, "updatePromptTrustPrereleaseAvailable must be non-empty for \(resolved.rawValue)")

            for channel in AppUpdateChannel.allCases {
                let title = l10n.updateChannelTitle(channel).trimmingCharacters(in: .whitespacesAndNewlines)
                let scope = l10n.updateChannelScopeDescription(channel).trimmingCharacters(in: .whitespacesAndNewlines)
                let notice = l10n.updatePrereleaseStricterChannelNotice(for: channel).trimmingCharacters(in: .whitespacesAndNewlines)
                #expect(!title.isEmpty, "updateChannelTitle(\(channel.rawValue)) must be non-empty for \(resolved.rawValue)")
                #expect(!scope.isEmpty, "updateChannelScopeDescription(\(channel.rawValue)) must be non-empty for \(resolved.rawValue)")
                #expect(!notice.isEmpty, "updatePrereleaseStricterChannelNotice(\(channel.rawValue)) must be non-empty for \(resolved.rawValue)")
            }

            seenStableTitles.insert(l10n.updateChannelTitle(.stable))
            seenNotices.insert(l10n.updatePrereleaseStricterChannelNotice(for: .stable))

            for stage in AppReleaseStage.allCases {
                let badge = l10n.releaseStageBadge(stage).trimmingCharacters(in: .whitespacesAndNewlines)
                #expect(!badge.isEmpty, "releaseStageBadge(\(stage.rawValue)) must be non-empty for \(resolved.rawValue)")
            }
            #expect(l10n.releaseStageBadge(.nightly) == "Nightly")
            #expect(l10n.releaseStageBadge(.alpha) == "Alpha")
            #expect(l10n.releaseStageBadge(.beta) == "Beta")
            #expect(l10n.releaseStageBadge(.rc) == "RC")

            let switchError = l10n.updateChannelSwitchFailed("disk-error")
            #expect(switchError.contains("disk-error"), "updateChannelSwitchFailed must interpolate detail for \(resolved.rawValue)")
        }

        #expect(seenChannelLabels.count >= 4, "Expected distinct localized channel labels across 5 languages")
        #expect(seenStableTitles.count >= 4, "Expected distinct localized stable channel names across 5 languages")
        #expect(seenNotices.count == 5, "Expected distinct localized stricter-channel notices across all 5 languages")
    }
}
