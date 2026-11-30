import SwiftUI
import HimalayaCore
import HimalayaDesign

public struct TemplateEditorSheet: View {
    @Bindable public var viewModel: ProxyHubViewModel
    public let l10n: L10n

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @State private var draftJSON: String = ""
    @State private var errorMessage: String? = nil

    public init(viewModel: ProxyHubViewModel, l10n: L10n) {
        self.viewModel = viewModel
        self.l10n = l10n
    }

    public var body: some View {
        let isDark = colorScheme == .dark

        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(l10n.sectionTemplate)
                    .font(.system(size: 16, weight: .bold))
                    .foregroundStyle(HimalayaColor.textPrimary(isDark))
                Spacer()
                Text(verbatim: "{{SUBSCRIPTION_TAGS}} · {{TCP_TAGS}} · {{FIRST_TCP_TAG}} · {{SUBSCRIPTION_OUTBOUNDS}}")
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(HimalayaColor.textTertiary(isDark))
                    .lineLimit(1)
            }

            TextEditor(text: $draftJSON)
                .font(.system(size: 12, design: .monospaced))
                .autocorrectionDisabled(true)
                .scrollContentBackground(.hidden)
                .himalayaOverlayScrollers()
                .padding(10)
                .background(
                    HimalayaColor.inputSurface(isDark),
                    in: RoundedRectangle(cornerRadius: HimalayaRadius.control, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: HimalayaRadius.control, style: .continuous)
                        .strokeBorder(HimalayaColor.borderControl(isDark), lineWidth: 1)
                )
                .onChange(of: draftJSON) { _, _ in
                    if errorMessage != nil {
                        errorMessage = nil
                    }
                }

            ReservedErrorSlot(message: errorMessage)

            HStack(spacing: 10) {
                HimalayaSecondaryButton(l10n.resetDefault, systemImage: "arrow.counterclockwise") {
                    viewModel.resetCustomTemplate()
                    draftJSON = SingBoxTemplateCompiler.defaultTemplateJSON(for: viewModel.singBoxProfile)
                    errorMessage = nil
                }

                Spacer()

                HimalayaSecondaryButton(l10n.cancel) {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                HimalayaPrimaryButton(l10n.save, size: .standard) {
                    let normalized = SingBoxTemplateCompiler.normalizeSmartQuotes(draftJSON)
                    draftJSON = normalized
                    if let err = viewModel.saveCustomTemplate(normalized) {
                        errorMessage = err
                    } else {
                        dismiss()
                    }
                }
                .keyboardShortcut(.return, modifiers: .command)
            }
        }
        .padding(20)
        .frame(minWidth: 620, minHeight: 480)
        .background(HimalayaColor.canvas(isDark))
        .onAppear {
            if let custom = viewModel.singBoxProfile.customTemplateJSON, !custom.isEmpty {
                draftJSON = custom
            } else {
                draftJSON = SingBoxTemplateCompiler.defaultTemplateJSON(for: viewModel.singBoxProfile)
            }
        }
    }
}

public struct ConfigPreviewSheet: View {
    @Bindable public var viewModel: ProxyHubViewModel
    public let l10n: L10n

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @State private var compiledText: String = ""

    public init(viewModel: ProxyHubViewModel, l10n: L10n) {
        self.viewModel = viewModel
        self.l10n = l10n
    }

    public var body: some View {
        let isDark = colorScheme == .dark

        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(verbatim: "config.json")
                    .font(.system(size: 16, weight: .bold, design: .monospaced))
                    .foregroundStyle(HimalayaColor.textPrimary(isDark))
                Spacer()
                HimalayaSecondaryButton(l10n.close) {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
            }

            HimalayaScrollView([.vertical, .horizontal]) {
                Text(verbatim: compiledText)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(HimalayaColor.textPrimary(isDark))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
            }
            .background(
                HimalayaColor.inputSurface(isDark),
                in: RoundedRectangle(cornerRadius: HimalayaRadius.control, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: HimalayaRadius.control, style: .continuous)
                    .strokeBorder(HimalayaColor.borderControl(isDark), lineWidth: 1)
            )
        }
        .padding(20)
        .frame(minWidth: 620, minHeight: 480)
        .background(HimalayaColor.canvas(isDark))
        .task {
            compiledText = viewModel.previewCompiledConfigText()
        }
    }
}
