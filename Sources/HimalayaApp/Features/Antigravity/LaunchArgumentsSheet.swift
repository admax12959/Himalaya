import AppKit
import HimalayaCore
import HimalayaDesign
import HimalayaInfra
import SwiftUI

private enum ArgumentsCopyTarget: Equatable, Sendable {
    case none
    case argv
    case env
    case agyCLI
    case fullCommand
}

public struct LaunchArgumentsSheet: View {
    public let config: ProxyConfig
    public let sourceAppPath: String
    public let agyCLIPath: String?
    public let l10n: L10n
    public let onClose: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    @State private var copiedTarget: ArgumentsCopyTarget = .none
    @State private var copyResetTask: Task<Void, Never>?

    public init(
        config: ProxyConfig,
        sourceAppPath: String,
        agyCLIPath: String? = nil,
        l10n: L10n,
        onClose: @escaping () -> Void
    ) {
        self.config = config
        self.sourceAppPath = sourceAppPath
        self.agyCLIPath = agyCLIPath
        self.l10n = l10n
        self.onClose = onClose
    }

    public var body: some View {
        let isDark = colorScheme == .dark
        let increasedContrast = colorSchemeContrast == .increased
        let buildResult = buildPreviewParameters()

        HimalayaSheetChrome(
            title: l10n.argsSheetTitle,
            systemImage: "terminal",
            iconTone: .accent,
            size: .editor,
            cancelTitle: l10n.close,
            closeHelpText: l10n.close,
            onClose: onClose
        ) {
            if case .ready(let preview) = buildResult {
                HimalayaPrimaryButton(
                    l10n.argsCopyCommandButton,
                    systemImage: "doc.on.doc",
                    isConfirmed: copiedTarget == .fullCommand
                ) {
                    copyToPasteboard(preview.fullCommandText, target: .fullCommand)
                }
            }
        } content: {
            switch buildResult {
            case .failed(let errorMessage):
                HimalayaErrorCardView(
                    summary: errorMessage,
                    showDetailsLabel: l10n.showDetails,
                    hideDetailsLabel: l10n.hideDetails,
                    copyHelpText: l10n.copyAction
                )

            case .ready(let preview):
                codeSection(
                    title: l10n.argsSectionArgv,
                    code: preview.argvText,
                    copyHelpText: l10n.argsCopyArgvHelp,
                    target: .argv,
                    isDark: isDark,
                    increasedContrast: increasedContrast
                )

                codeSection(
                    title: l10n.argsSectionEnv,
                    code: preview.envText,
                    copyHelpText: l10n.argsCopyEnvHelp,
                    target: .env,
                    isDark: isDark,
                    increasedContrast: increasedContrast
                )

                codeSection(
                    title: l10n.argsSectionAgyCLI,
                    code: preview.agyCLICommandText,
                    copyHelpText: l10n.agAgyCopyCommandHelp,
                    target: .agyCLI,
                    isDark: isDark,
                    increasedContrast: increasedContrast
                )

                HStack(alignment: .top, spacing: 8) {
                    HimalayaIcon("checkmark.shield.fill", size: 13)
                        .foregroundStyle(HimalayaColor.statusGreen(isDark))
                        .padding(.top, 1)
                        .accessibilityHidden(true)

                    Text(l10n.argsComplianceNotice(sourceAppPath))
                        .font(.system(size: 12))
                        .foregroundStyle(HimalayaColor.textSecondary(isDark))
                        .lineSpacing(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.top, 2)
            }
        }
        .onDisappear {
            copyResetTask?.cancel()
            copyResetTask = nil
        }
    }

    @ViewBuilder
    private func codeSection(
        title: String,
        code: String,
        copyHelpText: String,
        target: ArgumentsCopyTarget,
        isDark: Bool,
        increasedContrast: Bool
    ) -> some View {
        let codeShape = RoundedRectangle(cornerRadius: HimalayaRadius.cardInner, style: .continuous)

        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(HimalayaColor.textSecondary(isDark))
                    .lineLimit(1)

                Spacer(minLength: 8)

                HimalayaIconButton(
                    systemImage: "doc.on.doc",
                    helpText: copyHelpText,
                    isConfirmed: copiedTarget == target
                ) {
                    copyToPasteboard(code, target: target)
                }
            }

            HimalayaScrollView(.horizontal, indicators: .overlay) {
                Text(verbatim: code)
                    .font(.system(size: 12, weight: .regular, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(HimalayaColor.textPrimary(isDark))
                    .textSelection(.enabled)
                    .lineSpacing(3)
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .background(HimalayaColor.inputSurface(isDark), in: codeShape)
            .overlay(
                codeShape.strokeBorder(
                    HimalayaColor.borderSubtle(isDark, increasedContrast: increasedContrast),
                    lineWidth: 1
                )
            )
        }
    }

    private struct LaunchPreviewPayload {
        let argvText: String
        let envText: String
        let agyCLICommandText: String
        let fullCommandText: String
    }

    private enum LaunchPreviewState {
        case ready(LaunchPreviewPayload)
        case failed(String)
    }

    private func buildPreviewParameters() -> LaunchPreviewState {
        do {
            let params = try DirectOriginalEngine.buildLaunchParameters(config: config)
            let executablePath = resolvedExecutablePath()
            let quotedExec = Self.shellQuote(executablePath)
            let quotedArgs = params.arguments.map(Self.shellQuote)
            let argvText = ([quotedExec] + quotedArgs).joined(separator: " \\\n  ")

            let sortedEnv = params.environment.sorted { lhs, rhs in
                lhs.key.localizedCaseInsensitiveCompare(rhs.key) == .orderedAscending
                    || (lhs.key.caseInsensitiveCompare(rhs.key) == .orderedSame && lhs.key < rhs.key)
            }
            let envLines = sortedEnv.map { "\($0.key)=\(Self.shellQuote($0.value))" }
            let envText = envLines.isEmpty ? "# (direct / transparent gateway — no proxy env vars injected)" : envLines.joined(separator: "\n")

            let unsetKeys: [String] = switch config.routingMode {
            case .direct:
                DirectOriginalEngine.managedProxyEnvironmentKeys
            case .externalProxy:
                config.supportsHTTPProxy ? [] : DirectOriginalEngine.httpOnlyProxyEnvironmentKeys
            }
            let unsetArgs = unsetKeys.map { "-u \($0)" }
            let envPrefixItems = unsetArgs + envLines

            let fullCommandText: String
            if envPrefixItems.isEmpty {
                fullCommandText = argvText
            } else {
                let envInline = envPrefixItems.joined(separator: " \\\n  ")
                fullCommandText = "env \\\n  \(envInline) \\\n  \(argvText)"
            }

            let agyPlan = try AgyCLILauncher.buildLaunchPlan(
                executablePath: agyCLIPath ?? "agy",
                config: config
            )

            return .ready(
                LaunchPreviewPayload(
                    argvText: argvText,
                    envText: envText,
                    agyCLICommandText: agyPlan.shellCommand,
                    fullCommandText: fullCommandText
                )
            )
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    private func resolvedExecutablePath() -> String {
        let appURL = URL(fileURLWithPath: sourceAppPath, isDirectory: true)
        if let execURL = Bundle(url: appURL)?.executableURL {
            return execURL.standardizedFileURL.path
        }
        return "\(sourceAppPath)/Contents/MacOS/Antigravity"
    }

    private static func shellQuote(_ value: String) -> String {
        let safeScalars = value.unicodeScalars.allSatisfy { scalar in
            (scalar >= "A" && scalar <= "Z")
                || (scalar >= "a" && scalar <= "z")
                || (scalar >= "0" && scalar <= "9")
                || scalar == "_"
                || scalar == "-"
                || scalar == "="
                || scalar == "."
                || scalar == ":"
                || scalar == "/"
                || scalar == ","
                || scalar == "@"
                || scalar == "%"
                || scalar == "+"
        }
        if !value.isEmpty && safeScalars {
            return value
        }
        let escaped = value.replacingOccurrences(of: "'", with: "'\\''")
        return "'\(escaped)'"
    }

    private func copyToPasteboard(_ text: String, target: ArgumentsCopyTarget) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)

        copiedTarget = target
        HimalayaToastCenter.shared.show(
            l10n.copiedToast,
            tone: .success,
            deduplicationKey: "antigravity.args.copied"
        )

        copyResetTask?.cancel()
        copyResetTask = Task { @MainActor in
            do {
                try await Task.sleep(for: .milliseconds(1200))
            } catch {
                return
            }
            if !Task.isCancelled && copiedTarget == target {
                copiedTarget = .none
            }
        }
    }
}
