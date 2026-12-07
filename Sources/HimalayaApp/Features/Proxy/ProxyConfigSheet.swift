import HimalayaCore
import HimalayaDesign
import SwiftUI

private enum ProxyProfileEditorMode: Equatable, Sendable {
    case idle
    case savingNew
}

/// Progressive-disclosure proxy configuration sheet backed by `HimalayaSheetChrome`.
/// Auto-scans local proxies, TUN adapters, and transparent gateways on open, and surfaces
/// compact Proxy Profiles management without altering fixed sheet dimensions.
internal struct ProxyConfigSheet: View {
    @Bindable var proxyHub: ProxyHubViewModel
    let preferencesController: AppPreferencesController
    let l10n: L10n
    let onClose: @MainActor (Bool) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.himalayaTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var validationPulse = 0
    @State private var editorMode: ProxyProfileEditorMode = .idle
    @State private var newProfileNameDraft = ""
    @State private var profileError: ProxyProfileError? = nil
    @FocusState private var isProfileNameFocused: Bool

    var body: some View {
        let isDark = colorScheme == .dark

        HimalayaSheetChrome(
            title: l10n.sentinelConfigSheetTitle,
            systemImage: "slider.horizontal.3",
            iconTone: .accent,
            size: .editor,
            cancelTitle: l10n.close,
            closeHelpText: l10n.close,
            onClose: { onClose(false) },
            subheader: {
                profileSubheader(isDark: isDark)
            },
            leadingFooter: {
                EmptyView()
            },
            primaryFooter: {
                HimalayaPrimaryButton(
                    l10n.sentinelSaveAndProbe,
                    systemImage: "bolt.horizontal.fill"
                ) {
                    guard commitCurrentDraftEndpointIfNeeded() else { return }
                    onClose(true)
                }
            }
        ) {
            ProxyHubExternalCard(
                viewModel: proxyHub,
                l10n: l10n,
                validationPulse: validationPulse
            )
        }
        .task {
            proxyHub.refreshDiscoveredChannels()
        }
    }

    // MARK: - Pinned Profile Switcher Bar

    @ViewBuilder
    private func profileSubheader(isDark: Bool) -> some View {
        let profiles = proxyHub.profiles
        let matched = proxyHub.matchedProfile
        let active = proxyHub.activeProfile
        let isModified = active != nil && proxyHub.isActiveProfileModified
        let currentTitle = matched?.name ?? active?.name ?? l10n.proxyProfileUnsaved
        let selectedID = matched?.id ?? active?.id
        let isBusy = proxyHub.activeJob != nil
        let onSelectProfile: @MainActor @Sendable (UUID) -> Void = { profileID in
            selectProfile(id: profileID)
        }

        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 10) {
                HStack(spacing: 6) {
                    Text(l10n.proxyProfilesLabel)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(HimalayaColor.textSecondary(isDark))
                        .lineLimit(1)

                    if isModified {
                        Circle()
                            .fill(theme.accent)
                            .frame(width: 5, height: 5)
                            .accessibilityHidden(true)
                    }
                }

                Spacer(minLength: 8)

                HimalayaMenuButton(currentTitle, truncationMode: .tail, isDisabled: isBusy) {
                    ForEach(profiles) { @Sendable profile in
                        ProxyConfigProfileMenuOption(
                            profile: profile,
                            isSelected: profile.id == selectedID,
                            onSelect: onSelectProfile
                        )
                    }

                    if !profiles.isEmpty {
                        Divider()
                    }

                    Button(l10n.proxyProfileSaveNew) {
                        beginSavingNewProfile()
                    }

                    if isModified {
                        Button(l10n.proxyProfileUpdateCurrent) {
                            updateActiveProfile()
                        }
                    }

                    if let active {
                        Divider()
                        Button(l10n.proxyProfileDelete, role: .destructive) {
                            deleteProfile(id: active.id)
                        }
                    }
                }
                .frame(minWidth: 168, maxWidth: 260)
                .help(l10n.proxyProfileSwitchHelp)
                .accessibilityLabel(l10n.proxyProfileSwitchHelp)
            }

            if editorMode == .savingNew {
                HStack(spacing: 8) {
                    TextField(l10n.proxyProfileNamePlaceholder, text: $newProfileNameDraft)
                        .font(.system(size: 12))
                        .himalayaInputChrome(isError: profileError != nil)
                        .focused($isProfileNameFocused)
                        .accessibilityLabel(l10n.proxyProfileNamePlaceholder)
                        .onSubmit {
                            guard HimalayaKeyboardSafety.canHandleCustomKeyEvent() else { return }
                            commitSaveNewProfile()
                        }

                    HimalayaPrimaryButton(l10n.proxyProfileSaveConfirm) {
                        commitSaveNewProfile()
                    }

                    HimalayaSecondaryButton(l10n.cancel) {
                        cancelSaveNewProfile()
                    }
                }
                .transition(.opacity)
                .onChange(of: newProfileNameDraft) { _, _ in
                    if profileError != nil {
                        profileError = nil
                    }
                }
            }

            if let profileError {
                Text(errorMessage(for: profileError))
                    .font(.system(size: 11.5))
                    .foregroundStyle(HimalayaColor.statusRed(isDark))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: - Profile Actions

    private func commitCurrentDraftEndpointIfNeeded() -> Bool {
        if proxyHub.routingMode == .externalProxy {
            guard proxyHub.commitSmartEndpoint(proxyHub.smartEndpointText) else {
                validationPulse &+= 1
                HimalayaHaptics.tap()
                return false
            }
        } else {
            proxyHub.confirmCurrentConfig()
        }
        return true
    }

    private func selectProfile(id: UUID) {
        profileError = nil
        if editorMode == .savingNew {
            withAnimation(HimalayaMotion.fast(reduceMotion: reduceMotion)) {
                editorMode = .idle
            }
            newProfileNameDraft = ""
        }
        guard let switched = proxyHub.selectProfile(id: id) else { return }
        HimalayaHaptics.snap()
        HimalayaToastCenter.shared.show(
            l10n.proxyProfileSwitchedToast(switched.name),
            tone: .success,
            deduplicationKey: "proxy.profile.switched"
        )
    }

    private func beginSavingNewProfile() {
        if proxyHub.profiles.count >= ProxyProfile.maxCount {
            profileError = .limitReached
            HimalayaHaptics.tap()
            return
        }
        profileError = nil
        newProfileNameDraft = ""
        withAnimation(HimalayaMotion.fast(reduceMotion: reduceMotion)) {
            editorMode = .savingNew
        }
        isProfileNameFocused = true
    }

    private func cancelSaveNewProfile() {
        profileError = nil
        newProfileNameDraft = ""
        isProfileNameFocused = false
        withAnimation(HimalayaMotion.fast(reduceMotion: reduceMotion)) {
            editorMode = .idle
        }
    }

    private func commitSaveNewProfile() {
        guard commitCurrentDraftEndpointIfNeeded() else { return }
        switch proxyHub.saveCurrentAsProfile(name: newProfileNameDraft) {
        case .success(let saved):
            HimalayaHaptics.snap()
            profileError = nil
            newProfileNameDraft = ""
            isProfileNameFocused = false
            withAnimation(HimalayaMotion.fast(reduceMotion: reduceMotion)) {
                editorMode = .idle
            }
            HimalayaToastCenter.shared.show(
                l10n.proxyProfileSavedToast(saved.name),
                tone: .success,
                deduplicationKey: "proxy.profile.saved"
            )

        case .failure(let error):
            profileError = error
            HimalayaHaptics.tap()
        }
    }

    private func updateActiveProfile() {
        guard commitCurrentDraftEndpointIfNeeded() else { return }
        switch proxyHub.updateActiveProfile() {
        case .success(let updated):
            HimalayaHaptics.snap()
            profileError = nil
            HimalayaToastCenter.shared.show(
                l10n.proxyProfileSavedToast(updated.name),
                tone: .success,
                deduplicationKey: "proxy.profile.saved"
            )

        case .failure(let error):
            profileError = error
            HimalayaHaptics.tap()
        }
    }

    private func deleteProfile(id: UUID) {
        guard let deleted = proxyHub.deleteProfile(id: id) else { return }
        HimalayaHaptics.tap()
        profileError = nil
        HimalayaToastCenter.shared.show(
            l10n.proxyProfileDeletedToast(deleted.name),
            tone: .info,
            deduplicationKey: "proxy.profile.deleted"
        )
    }

    private func errorMessage(for error: ProxyProfileError) -> String {
        switch error {
        case .emptyName:
            return l10n.proxyProfileEmptyName
        case .nameTooLong:
            return "\(l10n.proxyProfileEmptyName) (1–\(ProxyProfile.maxNameLength))"
        case .duplicateName:
            return l10n.proxyProfileDuplicateName
        case .limitReached:
            return l10n.proxyProfileLimitReached
        case .notFound:
            return l10n.proxyProfileUnsaved
        }
    }
}

// MARK: - DisplayLink-Safe Profile Menu Option

private struct ProxyConfigProfileMenuOption: View {
    let profile: ProxyProfile
    let isSelected: Bool
    let onSelect: @MainActor @Sendable (UUID) -> Void

    nonisolated init(
        profile: ProxyProfile,
        isSelected: Bool,
        onSelect: @escaping @MainActor @Sendable (UUID) -> Void
    ) {
        self.profile = profile
        self.isSelected = isSelected
        self.onSelect = onSelect
    }

    var body: some View {
        Button {
            onSelect(profile.id)
        } label: {
            if isSelected {
                Label(profile.name, systemImage: "checkmark")
            } else {
                Text(verbatim: profile.name)
            }
        }
    }
}
